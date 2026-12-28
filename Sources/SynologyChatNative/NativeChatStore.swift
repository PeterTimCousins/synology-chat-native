import AppKit
import SwiftUI
import OSLog
import Combine
import UniformTypeIdentifiers

@MainActor
final class NativeChatPreviewModel: ObservableObject {
    @Published var channels: [ChatChannel] = [] {
        didSet {
            sidebarCache = nil
            channelsByID = Dictionary(channels.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            if !recordingProgress.isEmpty || !otherRecordings.isEmpty, let id = selection {
                let previous = oldValue.first { $0.id == id }
                if !canRead(id) || previous?.encrypted != selectedChannel?.encrypted ||
                    previous?.channel_key_enc != selectedChannel?.channel_key_enc {
                    retireOtherRecordings()
                    recordingProgress.removeAll()
                }
            }
            for old in oldValue where channelsByID[old.id] == nil && holdsUnsentText(in: old.id) {
                titlesOfUnsentText[old.id] = titlesOfUnsentText[old.id] ?? title(old)
            }
            // A listed conversation has its own name, which can change until it is lost.
            if !titlesOfUnsentText.isEmpty { titlesOfUnsentText = titlesOfUnsentText.filter { channelsByID[$0.key] == nil } }
            for viewer in Array(originalWindows.values) { viewer.checkAccess() }
            updateDockBadge()
            if draftStore?.scope != nil, oldValue.contains(where: { old in
                !old.encrypted && !channels.contains(where: { $0.id == old.id && !$0.encrypted && $0.is_closed != true })
            }) { flushRecoverableDrafts() }
            else { persistRecoverableDrafts() }
            if let id = selection, let old = oldValue.first(where: { $0.id == id }), let current = channels.first(where: { $0.id == id }),
               old.type != current.type || old.encrypted != current.encrypted || old.channel_key_enc != current.channel_key_enc { refreshSidebarAnchor() }
            if let scope = loadedHistoryContentScope, scope.channel == selection, scope.token == historyViewportToken,
               selectedChannel.map(historyContentScope) != scope || !canRead(scope.channel) {
                discardMainHistoryWindow()
            }
            if let context = composerAttachmentContext {
                let current = channels.first { $0.id == context.channelID }
                if current?.is_joined == false || current == nil || current?.encrypted != context.encrypted || current?.channel_key_enc != context.keyEnvelope { cancelComposerAttachmentPreparation() }
            }
            if let context = attachmentPicker?.context {
                let current = channels.first { $0.id == context.channelID }
                if current?.is_joined == false || !canRead(context.channelID) || current?.encrypted != context.encrypted || current?.channel_key_enc != context.keyEnvelope {
                    cancelAttachmentPicker()
                }
            }
            if let batch = attachmentBatch {
                let current = channels.first { $0.id == batch.channelID }
                if current?.is_joined == false || current == nil || current?.encrypted != batch.encrypted || current?.channel_key_enc != batch.keyEnvelope { discardAttachmentBatch() }
            }
            dropUploadsOfChangedConversations()
            if let context = savedFileOpenContext, context.record.encrypted,
               !canReadDownload(context.record) || downloadEnvelope(context.record) != context.keyEnvelope {
                cancelPendingSavedFileOpen()
            }
            if let post = documentPreviewPost {
                let previous = oldValue.first { $0.id == post.channel_id }
                let current = channels.first { $0.id == post.channel_id }
                if previous == nil || current?.is_joined == false || !canRead(post.channel_id)
                    || previous?.encrypted != current?.encrypted || previous?.channel_key_enc != current?.channel_key_enc { closeDocumentPreview() }
                else if (searchDocumentOwner != nil && !canPreviewSearchDocument(post)) || (collectionDocumentSource != nil && !canPreviewCollectionDocument(post)) { closeDocumentPreview() }
            }
            if let post = imageViewerPost {
                let previous = oldValue.first { $0.id == post.channel_id }
                let current = channels.first { $0.id == post.channel_id }
                if previous == nil || current?.is_joined == false || !canRead(post.channel_id) || previous?.encrypted != current?.encrypted
                    || previous?.channel_key_enc != current?.channel_key_enc { closeImageViewer() }
            }
            if searchImageOwner != nil {
                imageViewerPosts = imageViewerPosts.filter { searchImageInCollection ? canReadCollectionImage($0) : canReadSearchImage($0) }
                imageViewerUpdates = imageViewerUpdates.filter { searchImageInCollection ? canReadImageSource($0.value) : canReadSearchResult($0.value) }
                if let post = imageViewerPost,!imageViewerPosts.contains(where:{ $0.id == post.id }) { closeImageViewer() }
            }
        }
    }
    @Published private(set) var slashCommandRequest: NativeSlashCommandRequest?
    /// A command that left the composer and has no answer yet.
    @Published private(set) var submittedSlashCommand: NativeSubmittedSlashCommand? {
        didSet { if submittedSlashCommand == nil, oldValue != nil { flushRecoverableDrafts() } }
    }
    /// Answers shown only in this window, never sent or stored.
    @Published var slashReplies: [NativeSlashReply] = []
    var openHelpPage: (URL) -> Bool = { NSWorkspace.shared.open($0) }
    @Published private(set) var quickSwitcherBusy = false
    @Published private(set) var pendingConversationStarts: [String: ChatConversationStartIntent] = [:]
    /// The start that is running now. It is saved already, but nothing is in doubt yet.
    @Published private var runningConversationStart: String?
    @Published private(set) var conversationStartRecoveryError: String?
    private let conversationStartJournal: ChatConversationStartJournal
    @Published private(set) var pendingEncryptedConversationStarts:[UUID:ChatEncryptedConversationIntent] = [:]
    @Published private(set) var encryptedConversationRecoveryError:String?
    private let encryptedConversationJournal:ChatEncryptedConversationJournal
    private var encryptedConversationRecoveryScope:String?
    @Published private(set) var botBrowserBusy = false
    @Published private(set) var blockedBotIDs: Set<Int64> = []
    @Published private(set) var pendingBotSubscriptions: [Int64: ChatBotSubscriptionIntent] = [:]
    @Published private(set) var botSubscriptionRecoveryError: String?
    private let botSubscriptionJournal: ChatBotSubscriptionJournal
    @Published private(set) var webhookBusy = false
    @Published private(set) var uncertainWebhookIDs: Set<Int64> = []
    @Published private(set) var uncertainWebhookCreates: Set<ChatWebhookKind> = []
    enum EncryptionReminder { case sent, unconfirmed }
    @Published private(set) var encryptionReminders: [Int64: EncryptionReminder] = [:]
    private var uncertainWebhookRotations: [Int64: String] = [:]
    private let webhookActionJournal:ChatWebhookActionJournal
    private var webhookRecoveryScope:String?
    @Published private(set) var webhookRecoveryError:String?
    @Published private(set) var pendingWebhookActions:[String:ChatWebhookActionIntent] = [:]
    @Published private(set) var pendingEncryptedCreations:[UUID:ChatEncryptedCreationIntent] = [:]
    @Published private(set) var encryptedCreationRecoveryError:String?
    private let encryptedCreationJournal:ChatEncryptedCreationJournal
    private var encryptedCreationRecoveryScope:String?
    var canCreateEncryptedChannel:Bool {
        canCreateNamedChannel && !sending && !serverPolicy.encryptionDisabled && encryptionUnlocked && encryptionKeyPair?.isInitialized == true
            && currentUserID != nil && encryptedCreationRecoveryError == nil && pendingEncryptedCreations.isEmpty
    }
    @Published private(set) var pendingInvitations:[Int64:ChatChannelInvitationIntent] = [:]
    @Published private(set) var invitationRecoveryError:String?
    private let invitationJournal:ChatChannelInvitationJournal
    private var invitationRecoveryScope:String?
    @Published private(set) var pendingForwards:[String:ChatForwardIntent] = [:]
    @Published private(set) var forwardRecoveryError:String?
    @Published private(set) var forwardRecoveryBusy = false
    private let forwardJournal:ChatForwardJournal
    private var forwardRecoveryScope:String?
    @Published private(set) var slashBusy = false
    @Published private(set) var uncertainSlashInvocations: Set<String> = []
    @Published private(set) var pendingSlashInvocations:[String:ChatSlashActionIntent] = [:]
    @Published private(set) var slashRecoveryError:String?
    private let slashActionJournal:ChatSlashActionJournal
    private var slashRecoveryScope:String?
    @Published private(set) var botActionsPending: Set<Int64> = []
    @Published private(set) var uncertainBotActions: [Int64: ChatBotActionSelection] = [:]
    @Published private(set) var botActionStatus: [Int64: String] = [:]
    @Published private(set) var pendingBotActionReceipts: [Int64: ChatBotActionIntent] = [:]
    @Published private(set) var botActionRecoveryError: String?
    private let botActionJournal: ChatBotActionJournal
    @Published private(set) var administratorStatus: ChatAdministratorStatus?
    private var administratorStatusGeneration: Int?
    private var administratorStatusUserID: Int64?
    private var administratorReadRevision = UUID()
    @Published private(set) var pendingPromotions: [Int64: ChatChannelPromotionAttempt] = [:]
    @Published private(set) var promotionRecoveryError:String?
    private let promotionJournal:ChatChannelPromotionJournal
    private var promotionRecoveryScope:String?
    @Published var calendarSettingsBusy = false
    @Published var calendarSettingsNeedRefresh = false
    private var calendarPreferenceReadRevision = UUID()
    @Published var calendarDetection: Bool?
    @Published var calendarBusy = false
    @Published var uncertainCalendarPosts: Set<Int64> = []
    @Published private(set) var calendarRecoveryError: String?
    private let calendarCreationJournal: ChatCalendarCreationJournal
    private var calendarRecoveryScope: String?
    private var calendarCreationReceipts: [Int64: ChatCalendarCreationIntent] = [:]
    private var calendarDetectionTask: Task<Void, Never>?
    private var calendarDetectionRetryDate = Date.distantPast
    private var liveStartRetry: Task<Void, Never>?
    /// A reconnect ends other background reads, but a message that has arrived must still be announced.
    private var notificationTaskIDs: Set<UUID> = []
    private var notificationReads: [ChatNotificationDestination] = []
    private var presenceRefresh: Task<Void, Never>?
    @Published var posts: [ChatPost] = [] { didSet { reconcileReaderDocument(); updateNewMessagesDivider(); noteDeliveredMessages(in: posts); checkParkedMessageEdit() } }
    /// The first unread message in the open conversation. Both timeline readers draw a divider above it.
    @Published private(set) var newMessagesPostID: Int64?
    private var newMessagesDivider = ChatNewMessagesDivider()
    // The conversation list can lag behind a read that this window has already made.
    private var readThroughByChannel: [Int64: Double] = [:]
    private func updateNewMessagesDivider() {
        newMessagesDivider.update(posts.map { .init(id: $0.id, time: $0.create_at, isOwn: $0.displayAuthorID == currentUserID) },
                                  hasEarlier: canLoadOlder, reading: selection != nil && visibleChannelID == selection)
        if newMessagesPostID != newMessagesDivider.postID { newMessagesPostID = newMessagesDivider.postID }
    }
    private func openNewMessagesDivider(leaving previous: Int64?) {
        if let previous, let read = newMessagesDivider.readThrough { readThroughByChannel[previous] = read }
        let viewed = selection.flatMap { id in channels.first { $0.id == id }?.last_view_at }
        let read = selection.flatMap { readThroughByChannel[$0] }
        newMessagesDivider = .init(lastViewed: [viewed, read].compactMap { $0 }.max())
        if newMessagesPostID != nil { newMessagesPostID = nil }
    }
    @Published private(set) var historyViewportToken = UUID()
    @Published private(set) var historyScrollRevision = UUID()
    @Published private(set) var latestHistoryScrollRevision = UUID()
    @Published private(set) var scrollAnchorAtTop = false
    @Published var scrollPostID: Int64? { didSet { historyScrollRevision = UUID() } }
    private var timelineViewport: (postID:Int64, atBottom:Bool)?
    private var timelineRecoveryAnchor:Int64?
    @Published var viewingMessageContext = false
    /// The page was loaded around the reader's last visit and opened at the first unread message.
    @Published private(set) var openedAtUnread = false
    /// Until the page is in place, an "at the bottom" report still describes the empty reader before it.
    @Published private var placingUnread = false
    /// Newer messages may exist that this page does not hold, so its last row is not the latest message.
    var pageEndsEarly: Bool { viewingMessageContext || ((openedAtUnread || missesLaterMessages) && canLoadNewer) }
    /// More arrived during an absence than a refresh reads back, so the page stops where the reader left it.
    @Published private(set) var missesLaterMessages = false
    /// The last message before an unfinished refresh. Anything newer in the page may have a gap before it.
    private var refreshBoundary: Int64?
    /// The last refresh failed, so an ordinary page may lack messages before the next live one.
    @Published private(set) var refreshFailed = false
    var holdsReadMarks: Bool { pageEndsEarly || placingUnread || refreshFailed }
    /// Messages from others that the reader has not reached.
    var newMessageCount: Int {
        if pageEndsEarly || refreshFailed { return max(0, selectedChannel?.unread ?? 0) }
        guard let seen = newMessagesDivider.seenThrough else { return 0 }
        return posts.filter { $0.displayAuthorID != currentUserID && $0.create_at > seen && !$0.hasDeletedSource(in: deletedPostIDs) }.count
    }
    private typealias MessageLocation = (channel: Int64, post: Int64, thread: Int64?)
    private var pendingLocation: MessageLocation?
    private enum ContextStatus { case pending, available, unavailable }
    private var contextRequest: (reader: UUID, location: MessageLocation, status: ContextStatus)?
    private var currentContextRequest: (location: MessageLocation, status: ContextStatus)? {
        guard let contextRequest, contextRequest.reader == historyViewportToken,
              contextRequest.location.channel == selection else { return nil }
        return (contextRequest.location, contextRequest.status)
    }
    @Published private var jumpHighlight: (channel: Int64, post: Int64, reader: UUID, start: Date)?

    func jumpHighlightStart(for post: ChatPost, inThread: Bool) -> Date? {
        guard let highlight = jumpHighlight, highlight.post == post.id,
              highlight.channel == post.channel_id, selection == post.channel_id,
              highlight.reader == (inThread ? nativeThreadViewportToken : historyViewportToken),
              !post.hasDeletedSource(in: deletedPostIDs) else { return nil }
        return highlight.start
    }

    var messageContextUnavailable: Bool {
        guard let request = currentContextRequest else { return false }
        let anchor = request.location.thread ?? request.location.post
        if deletedPostIDs.contains(anchor) { return true }
        if let source = posts.first(where: { $0.id == anchor }) { return (source.delete_at ?? 0) > 0 }
        return request.status == .unavailable
    }
    var notificationRouting = ChatNotificationRouting()
    private var revealWindow: (() -> Void)?
    let avatars = NativeAvatarStore()
    @Published private(set) var channelMemberIDs:[Int64:[Int64]] = [:] { didSet { forgetTitles() } }
    let memberListChanges = PassthroughSubject<Set<Int64>, Never>()
    private var memberReadIDs: [Int64: UUID] = [:]
    /// Claims in `memberReadIDs` that only wait for their next attempt. Another read may take these over.
    private var parkedMemberReads: [Int64: UUID] = [:]
    private var changedMemberships: Set<Int64> = []
    /// Off for the rest of the session once a direct read contradicts the conversation list.
    private(set) var trustsListedMembers = true
    /// When members were read during sign-in, so the first live refresh does not read them again.
    private var signInMemberReads: [Int64: Date]?
    private var accountReads: Task<NativeAccountReads, Error>?
    /// The member reads that sign-in started, for as long as `signInMemberReads` lasts.
    private var signInMemberTask: (id: UUID, requests: [Int64: UUID])?
    var memberReadRetryDelays: [TimeInterval] = [15, 60, 300]
    private var profileRefreshTask:Task<Void,Never>?
    private var profileRefreshID = UUID()
    private var publishedProfileReadID: UUID?
    @Published private(set) var mentionDirectoryRevision = UUID()
    @Published private(set) var profileConversationRoute = UUID()
    /// Changes when a notification opens its message, so that lists in front of the conversation close.
    @Published private(set) var notificationRoute = UUID()
    /// The person started writing before their click could be followed.
    @Published private(set) var notificationHeldForTyping = false
    private var textAtWaitingClick: String?
    @Published var directory: [ChatUser] = [] { didSet {
        usersByID = Dictionary(directory.map { ($0.user_id, $0) }, uniquingKeysWith: { first, _ in first })
        rebuildDisplayNames(); refreshMentionNames(directory)
    } }
    private(set) var usersByID: [Int64: ChatUser] = [:]
    private var channelsByID: [Int64: ChatChannel] = [:]
    /// Titles and the sorted sidebar are kept until something they are made of changes, because
    /// every character typed in the composer draws the window again.
    private var groupTitles: [Int64: String] = [:]
    private var sidebarCache: (inputs: NativeSidebarInputs, sections: [ChatSidebarSection])?
    private func forgetTitles() { groupTitles = [:]; sidebarCache = nil }
    @Published var names: [Int64: String] = [:] { didSet { forgetTitles() } }
    @Published var channelNames: [Int64: String] = [:] { didSet { sidebarCache = nil } }
    @Published private(set) var channelPermissions: ChatChannelPermissions?
    @Published var sessionNotices: [NativeSessionNotice] = []
    let searchMemory = NativeSearchMemory()
    private let lastConversations: NativeLastConversations?
    /// Where closing or hiding the open conversation returns to.
    private var previousConversationID: Int64?
    /// An unsaved message edit is keeping bulk-deleted history on screen in this conversation.
    private var bulkReloadChannelID: Int64?
    private var refusedLiveVersions: Set<String> = []
    /// A busy server refuses again and again. Its reason is given once, so that dismissing it lasts.
    private var explainedBusyCode: Int?
    /// False while a directory change is still waiting to be read.
    var directoryIsCurrent: Bool { publishedProfileReadID == profileRefreshID }
    @Published private(set) var channelManagementBusy = false
    @Published private(set) var unresolvedMembership:Set<Int64> = []
    @Published private(set) var unresolvedChannelDetails:Set<Int64> = []
    @Published private(set) var pendingChannelClosures:[Int64:ChatChannelClosePreparation] = [:]
    @Published private(set) var knownClosedChannelIDs:Set<Int64> = []
    @Published private(set) var channelActionRecoveryError:String?
    private let channelActionJournal:ChatChannelActionJournal
    let guestManagement: ChatGuestManagement
    let memberAccess = ChatMemberAccessRecovery()
    let encryptionChanges: ChatEncryptionChangeCoordinator
    let encryptionKeyExport = NativeEncryptionKeyExport()
    let archiveDeletions: ChatArchiveDeletionCoordinator
    private let managementConnectionIDProvider: (() -> String?)?
    private var channelActionScope:String?
    @Published private(set) var pendingHistoryArchives:[Int64:ChatHistoryArchivePreparation] = [:]
    /// How the last archive warning ended: true when the server confirmed it, false when the person cleared it.
    private(set) var historyArchiveOutcomes:[Int64:Bool] = [:]
    var canCreateNamedChannel: Bool { canInteract && !channelManagementBusy && channelPermissions?.allows("channel_create") == true }
    var hasPendingActions:Bool {
        !pendingChannelClosures.isEmpty || !pendingHistoryArchives.isEmpty || channelActionRecoveryError != nil
            || !pendingPromotions.isEmpty || promotionRecoveryError != nil || !pendingForwards.isEmpty || forwardRecoveryError != nil
            || !pendingInvitations.isEmpty || invitationRecoveryError != nil
            || !pendingEncryptedCreations.isEmpty || encryptedCreationRecoveryError != nil
            || !pendingEncryptedConversationStarts.isEmpty || encryptedConversationRecoveryError != nil
            || pendingConversationStarts.keys.contains { $0 != runningConversationStart }
    }
    func canInviteMembers(_ channel: ChatChannel) -> Bool {
        canInteract && currentUserID != nil && !channelManagementBusy && channel.id != 1
            && channel.supportsMemberInvitation && (!channel.encrypted || canRead(channel.id))
            && invitationRecoveryError == nil && pendingInvitations[channel.id] == nil && channelPermissions?.allows("channel_invite") == true
    }
    func canRemoveMember(_ user: ChatUser, channel: ChatChannel) -> Bool {
        canInteract && currentUserID != nil && !channelManagementBusy && channel.supportsMemberRemoval
            && user.type == "human" && user.human_type == "dsm" && channelPermissions?.allows("channel_kick") == true
            && user.user_id != currentUserID
    }
    /// The conversation changed without the person choosing it, so their next keys must not land in its message box.
    var movedByApp = false
    @Published var selection: Int64? {
        didSet {
            if let pastedSnippet, pastedSnippet.channelID != selection { self.pastedSnippet = nil }
            if let request = slashCommandRequest, request.channel.id != selection { dismissSlashCommands() }
            if selection != oldValue { movedByApp = false; threadEndedByItself = false }
            if selection != oldValue { retireOtherRecordings(); recordingProgress.removeAll() }
            if selection != oldValue { openNewMessagesDivider(leaving: oldValue) }
            if selection != oldValue { noteConversationChange(from: oldValue) }
            if selection != oldValue { typing.update(nil); typingReporter.open(channel: selection, draft: draft) }
            if selection != oldValue { composerEditRequest = nil; cancelAttachmentPicker();refreshSidebarAnchor();timelineViewport = nil;timelineRecoveryAnchor = nil;historyViewportToken = UUID() }
            if selection != oldValue,searchDocumentOwner != nil { closeDocumentPreview() }
            if let post = imageViewerPost,post.channel_id != selection { closeImageViewer() }
            if let post = documentPreviewPost,post.channel_id != selection { closeDocumentPreview() }
            if let batch = attachmentBatch,batch.channelID != selection { dismissAttachmentBatch() }
            if let context = composerAttachmentContext,context.channelID != selection { cancelComposerAttachmentPreparation() }
        }
    }
    private enum CollectionWatch { case all, channel(Int64), posts(Set<Int64>) }
    private var collectionWatches: [UUID: CollectionWatch] = [:]
    func watchCollection(_ id: UUID, channelID: Int64?) {
        collectionWatches[id] = channelID.map(CollectionWatch.channel) ?? .all
    }
    /// For a list of single messages from many conversations. Others that arrive there are of no interest to it.
    func watchPosts(_ id: UUID, _ posts: Set<Int64>) { collectionWatches[id] = .posts(posts) }
    func stopWatchingCollection(_ id: UUID) { collectionWatches[id] = nil }
    private func collectionWatchesChannel(_ channelID: Int64, postID: Int64) -> Bool {
        collectionWatches.values.contains { scope in switch scope { case .all: return true; case .channel(let id): return id == channelID; case .posts(let ids): return ids.contains(postID) } }
    }
    let collectionChanges = PassthroughSubject<ChatCollectionChange,Never>()
    private let latestReplyCache = NativeLatestReplyCache()
    let threadReplyArrivals = PassthroughSubject<Int64, Never>()
    /// The reader's own reply was accepted in this thread.
    let ownReplyArrivals = PassthroughSubject<Int64, Never>()
    private var pendingThreadCreations: [Int64: UUID] = [:]
    /// New messages that are still being read, each with its latest read.
    private var pendingArrivals: [Int64: UUID] = [:]
    let threadListChanges = PassthroughSubject<ChatThreadListChange,Never>()
    let collectionResyncs = PassthroughSubject<Int,Never>()
    private var libraryPresented = false
    private var presentedConversationSheets: Set<UUID> = []
    var conversationLibraryVisible: Bool {
        get { libraryPresented || !presentedConversationSheets.isEmpty }
        set {
            libraryPresented = newValue
            if newValue { clearCoveredReadTargets() }
        }
    }

    func setConversationSheet(_ id: UUID, presented: Bool) {
        if presented {
            if presentedConversationSheets.insert(id).inserted { clearCoveredReadTargets() }
        } else {
            presentedConversationSheets.remove(id)
        }
    }

    private func clearCoveredReadTargets() {
        updateReadingVisibility(active: false, atBottom: false)
        updateThreadReadingVisibility(active: false, atBottom: false)
    }
    @Published var connecting = false
    @Published private(set) var restoringSavedSession = false
    /// The saved sign-in is kept and tried again until the server can be reached.
    @Published private(set) var waitingForServer = false { didSet { if !waitingForServer { waitingReason = nil } } }
    /// Why the last attempt failed. Some causes, such as a bad certificate, need the user's attention.
    @Published private(set) var waitingReason: String?
    private let sessionRestore: NativeSessionRestore
    @Published var loadingHistory = false
    @Published var connected = false
    @Published var canLoadOlder = false { didSet { if canLoadOlder != oldValue { updateNewMessagesDivider() } } }
    @Published private(set) var canLoadNewer = false
    @Published var error: String? {
        willSet {
            messageEditErrorSession = nil
            // The text can hold a name. The lines before this one say what went wrong.
            if newValue != nil, newValue != error { ChatLog.note("An error was shown in the window") }
        }
    }
    @Published var liveStatus: ChatLiveStatus = .offline { didSet { if liveStatus != .live { typing.update(nil); typingReporter.stop() } else if oldValue != .live { uploads.resume() } } }
    let typing = NativeTypingPresence()
    private lazy var typingReporter = ChatTypingReporter { [weak self] signal in
        guard let self, let live = self.live else { return false }
        // Typing names only a thread, so the server applies it to the conversation this
        // connection entered. Never report it while that differs from the one on screen.
        if case .typing = signal {
            guard self.canInteract, let id = self.selection, self.readState?.entered == id else { return false }
        }
        return live.sendTyping(signal)
    }
    func composerEdited(focused: Bool) {
        guard let id = selection else { return }
        typingReporter.edited(channel: id, text: draft, focused: focused)
    }
    func replyEdited(focused: Bool) {
        guard let id = selection, let root = threadRoot else { return }
        typingReporter.edited(channel: id, thread: root.id, text: replyDraft, focused: focused)
    }
    func composerLostFocus() { typingReporter.stop() }
    @Published private(set) var pinStateNeedsRefresh: Set<Int64> = []
    @Published private(set) var postHashtagsNeedRefresh: Set<Int64> = []
    @Published private(set) var pendingMessageActions: Set<Int64> = [] {
        // The message may have left the page while its edit was being saved.
        didSet { if pendingMessageActions.count < oldValue.count { checkParkedMessageEdit() } }
    }
    @Published var parkedMessageEdit: NativeParkedMessageEdit? { didSet { parkedEditScrollRequest = nil } }
    @Published var parkedEditScrollRequest: UUID?
    @Published var hiddenMessageEditor: NativeHiddenMessageEditor?
    @Published private(set) var activeMessageEditor: UUID? {
        didSet {
            if let parked = parkedMessageEdit, parked.owner != activeMessageEditor { parkedMessageEdit = nil }
            guard oldValue != nil, activeMessageEditor == nil else { return }
            // Let the closing editor finish its own work before the history changes.
            Task { @MainActor [weak self] in
                self?.resumeDeferredConversationChanges()
                // A notification click must not tear down a live editor, so it waited until now.
                _ = self?.openPendingNotification()
            }
        }
    }
    private struct MessageEditorScope {
        let id:UUID
        let account:Int
        var encryption:Int
        let channel:Int64,post:Int64
        let encrypted:Bool,key:String?
        let thread:Int64?
        var baseline:ChatMessageEditBaseline
        var original: ChatPost
        var unsavedText: (() -> String?)?
        var sourceDeleted = false
        /// What this editor last sent. The message may show it even though the answer was lost.
        var sentText: String?
    }
    /// Text that can no longer be reached where it was written: an edit whose editor went away, a reply whose
    /// thread is gone, or anything written in a conversation that is no longer available.
    struct RecoveredThreadEdit: Identifiable {
        enum Source: Hashable { case edit(UUID), message(Int64), reply(Int64) }
        let id: Source
        let channelID: Int64
        let encrypted: Bool
        let text: String
        var threadClosed = true
        /// The name of a conversation that is no longer available.
        var lostConversation: String?
    }

    @Published private var recoveredThreadEdits: [RecoveredThreadEdit] = []
    /// Names of conversations that hold unsent text, because nothing else knows them once they are gone.
    private var titlesOfUnsentText: [Int64: String] = [:]
    private func holdsUnsentText(in channelID: Int64) -> Bool {
        drafts[channelID]?.isEmpty == false || threadDraftChannelIDs.contains { $0.value == channelID && threadDrafts[$0.key]?.isEmpty == false }
            || messageEditorScope?.channel == channelID || lockedDrafts.keys.contains { $0.channelID == channelID }
            || recoveredThreadEdits.contains { $0.channelID == channelID }
            || (uploads.jobs.map(\.batch) + [attachmentBatch].compactMap { $0 }).contains { $0.channelID == channelID && $0.writtenText != nil }
    }
    private func rememberTitlesOfUnsentText() {
        for channel in channels where holdsUnsentText(in: channel.id) { titlesOfUnsentText[channel.id] = title(channel) }
    }

    /// Waits for the current change to finish, because a reload can empty a list for a moment.
    private func checkParkedMessageEdit() {
        guard parkedMessageEdit != nil else { return }
        Task { @MainActor [weak self] in self?.reviewParkedMessageEdit() }
    }

    /// Shown in its own conversation. If that is gone, it is offered wherever the person is.
    private func offersRecovered(_ edit: RecoveredThreadEdit) -> Bool {
        if channelsByID[edit.channelID] != nil { return edit.channelID == selection && canRead(edit.channelID) && (!edit.encrypted || encryptionUnlocked) }
        return connected && (!edit.encrypted || encryptionUnlocked)
    }

    var recoveredThreadEdit: RecoveredThreadEdit? {
        guard var edit = recoveredThreadEdits.first(where: offersRecovered) ?? draftsWithoutComposer.first(where: offersRecovered) else { return nil }
        if channelsByID[edit.channelID] == nil { edit.lostConversation = titlesOfUnsentText[edit.channelID] ?? NativeLocalizedStrings.text("Conversation") }
        return edit
    }
    /// They stay drafts, so nothing changes if the conversation comes back.
    private var draftsWithoutComposer: [RecoveredThreadEdit] {
        func written(_ text: String) -> Bool { text.contains { !$0.isWhitespace } }
        let messages = drafts.filter { channelsByID[$0.key] == nil && written($0.value) }.sorted { $0.key < $1.key }.map { id, text in
            RecoveredThreadEdit(id: .message(id), channelID: id, encrypted: encryptedDraftChannels.contains(id), text: text)
        }
        return messages + threadDrafts.sorted { $0.key < $1.key }.compactMap { root, text in
            guard let channelID = threadDraftChannelIDs[root], written(text), root != threadRoot?.id,
                  channelsByID[channelID] == nil || deletedPostIDs.contains(root) else { return nil }
            return RecoveredThreadEdit(id: .reply(root), channelID: channelID, encrypted: encryptedDraftThreads.contains(root), text: text)
        }
    }
    func hasRecoveredEdit(in channelID: Int64) -> Bool { recoveredThreadEdits.contains { $0.channelID == channelID } }

    func discardRecoveredThreadEdit(_ id: RecoveredThreadEdit.Source) {
        guard recoveredThreadEdit?.id == id else { return }
        switch id {
        case .edit: recoveredThreadEdits.removeAll { $0.id == id }
        case .message(let channelID): drafts[channelID] = nil; encryptedDraftChannels.remove(channelID)
        case .reply(let root): threadDrafts[root] = nil; threadDraftChannelIDs[root] = nil; encryptedDraftThreads.remove(root)
        }
    }

    @discardableResult
    func copyRecoveredThreadEdit(_ id: RecoveredThreadEdit.Source, to pasteboard: NSPasteboard = .general) -> Bool {
        guard let edit = recoveredThreadEdit, edit.id == id else { return false }
        guard NativeDraftPasteboard.write(edit.text, names: mentionNames, to: pasteboard) else { return false }
        discardRecoveredThreadEdit(id)
        return true
    }

    private var messageEditErrorSession: UUID?
    /// Refreshing or reconnecting does not settle whether an edit was saved, so the text about it stays with its editor.
    private func clearError() {
        if messageEditErrorSession == nil || messageEditErrorSession != messageEditorScope?.id { error = nil }
    }
    private var messageEditorScope:MessageEditorScope? {
        didSet {
            if let session = messageEditErrorSession, session != messageEditorScope?.id { error = nil }
            // A deletion discovered during a save may still be hosting a thread-root editor.
            if let old = oldValue, old.sourceDeleted, old.id != messageEditorScope?.id,
               old.account == accountGeneration, !deletedPostIDs.contains(old.post) {
                applyPostDeletion(postID: old.post, channelID: old.channel, rootID: old.thread)
            }
        }
    }
    func editedMessageWasDeleted(owner: UUID) -> Bool {
        activeMessageEditor == owner && messageEditorScope?.sourceDeleted == true
    }

    /// A live deletion removes the message from canonical history. Only its active
    /// reader retains a row to host the user's in-memory editor until dismissal.
    func timelinePosts(inThread: Bool) -> [ChatPost] {
        let items = inThread ? replies : posts
        guard let scope = messageEditorScope, scope.sourceDeleted, activeMessageEditor != nil,
              scope.account == accountGeneration, scope.encryption == encryptionGeneration,
              let channel = selectedChannel, channel.id == scope.channel, canRead(channel.id),
              channel.encrypted == scope.encrypted, channel.channel_key_enc == scope.key,
              (scope.thread != nil) == inThread, !inThread || threadRoot?.id == scope.thread else { return items }
        var visible = items
        let index = visible.firstIndex { $0.id >= scope.post } ?? visible.endIndex
        if index == visible.endIndex || visible[index].id != scope.post {
            visible.insert(scope.original, at: index)
        }
        return visible
    }

    var isEditingMessage: Bool { activeMessageEditor != nil }
    var isSavingMessageEdit:Bool { messageEditorScope.map { pendingMessageActions.contains($0.post) } ?? false }
    struct ComposerEditRequest: Equatable {
        let id = UUID()
        let postID: Int64
        let channelID: Int64
        let rootID: Int64?
        let reader: UUID
    }
    @Published private var composerEditRequest: ComposerEditRequest?
    private var claimedComposerEdit: UUID?

    func editRequest(inThread: Bool) -> ComposerEditRequest? {
        guard let request = composerEditRequest, request.channelID == selection, request.rootID == nil || request.rootID == threadRoot?.id,
              (request.rootID != nil) == inThread,
              request.reader == (inThread ? nativeThreadViewportToken : historyViewportToken) else { return nil }
        return request
    }

    // Recheck this immediately before dispatch as the cutoff may pass during a preflight read.
    private func messagePolicyAllowsChanges(to post: ChatPost) -> Bool {
        guard post.type != "vote", post.type != "sticker", let policy = messageEditPolicy, policy.permits(post, now: scheduleNow),
              let channel = channels.first(where: { $0.id == post.channel_id }), messageChannelIsWritable(channel) else { return false }
        if let deadline = policy.deadline(for: post) { refreshMessageControls(at: deadline.addingTimeInterval(0.001 - (scheduleClock?.offset ?? 0))) }
        return true
    }
    static var changingTimePassed: String { NativeLocalizedStrings.text("The time allowed for changing this message has passed.") }
    /// The server's time limit for changing this message is over. Everything else would still allow it.
    func timeToChangePassed(_ post: ChatPost) -> Bool {
        guard let policy = messageEditPolicy, policy.enabled, let deadline = policy.deadline(for: post) else { return false }
        return deadline <= scheduleNow && canChangeOwnMessage(post)
    }

    /// Only the earliest visible deadline needs a timer. The refreshed controls register the next one.
    private func refreshMessageControls(at fireDate: Date) {
        if let timer = messageControlTimer, timer.isValid, timer.fireDate <= fireDate { return }
        messageControlTimer?.invalidate()
        let timer = Timer(fire: fireDate, interval: 0, repeats: false) { [weak self] _ in
            Task { @MainActor in self?.objectWillChange.send() }
        }
        messageControlTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    func canEditOrDeleteMessage(_ post: ChatPost) -> Bool {
        if let editor = messageEditorScope, editor.sourceDeleted, editor.post == post.id, editor.channel == post.channel_id { return false }
        return canChangeOwnMessage(post) && messagePolicyAllowsChanges(to: post)
    }

    private func messageChannelIsWritable(_ channel: ChatChannel) -> Bool {
        let peerID: Int64?
        if channel.type == "chatbot" {
            peerID = channel.creator_id
        } else if channel.type == "anonymous" {
            guard let members = channelMemberIDs[channel.id] else { return false }
            guard members.count == 2 else { return true }
            peerID = members.first { $0 != userID }
        } else { return true }
        guard let peerID, let peer = usersByID[peerID] else { return false }
        return peer.is_disabled != true && peer.deleted != true && (peer.delete_at ?? 0) <= 0 && (channel.type != "chatbot" || peer.has_url == true)
    }

    func lastEditablePost(channelID: Int64, rootID: Int64?) -> ChatPost? {
        guard selection == channelID, rootID == nil || threadRoot?.id == rootID, !sending, !isEditingMessage, canInteract,
              (rootID == nil ? draft : replyDraft).isEmpty,
              rootID == nil ? !loadingHistory : (!loadingThread && canComposeInThread) else { return nil }
        return (rootID == nil ? posts : replies).last { post in
            post.channel_id == channelID && (post.isReply ? post.thread_id : nil) == rootID
                && post.id != rootID && canEditOrDeleteMessage(post) && (post.file_props?.is_snippet != true || canReadSnippet(post))
        }
    }

    func requestInlineComposerEdit(_ post: ChatPost, rootID: Int64?) {
        composerEditRequest = .init(postID: post.id, channelID: post.channel_id, rootID: rootID,
                                    reader: rootID == nil ? historyViewportToken : nativeThreadViewportToken)
    }

    func claimComposerEdit(_ request: ComposerEditRequest, post: ChatPost, inThread: Bool) -> Bool {
        guard editRequest(inThread: inThread) == request, claimedComposerEdit != request.id, request.postID == post.id,
              let current = lastEditablePost(channelID: request.channelID, rootID: request.rootID),
              ChatMessageEditBaseline(post).matches(current), current.file_props?.is_snippet != true else { return false }
        claimedComposerEdit = request.id
        return true
    }

    func beginMessageEditing(owner: UUID,post:ChatPost? = nil, unsavedText: (() -> String?)? = nil) {
        messageEditorScope = post.flatMap { post in
            guard let channel = selectedChannel,post.channel_id == channel.id,canRead(channel.id) else { return nil }
            return MessageEditorScope(id:UUID(),account:accountGeneration,encryption:encryptionGeneration,channel:channel.id,post:post.id,
                                      encrypted:channel.encrypted,key:channel.channel_key_enc,thread:post.isReply ? post.thread_id : nil,
                                      baseline:ChatMessageEditBaseline(post), original:post, unsavedText:unsavedText)
        }
        activeMessageEditor = owner
    }
    func endMessageEditing(owner: UUID) {
        guard activeMessageEditor == owner else { return }
        activeMessageEditor = nil;messageEditorScope = nil
    }
    /// Keeps an unsaved edit when only its row was unloaded. Returns false when the edit should end with its row.
    func parkMessageEdit(_ edit: NativeParkedMessageEdit) -> Bool {
        guard activeMessageEditor == edit.owner, let scope = messageEditorScope, scope.post == edit.postID,
              isSavingMessageEdit || !edit.text.utf8.elementsEqual(edit.original.utf8) else { return false }
        guard scope.account == accountGeneration, scope.encryption == encryptionGeneration, scope.channel == selection,
              canRead(scope.channel), showsMessage(edit.postID, inThread: edit.inThread) else {
            recoverMessageEdit(owner: edit.owner, text: edit.text)
            return false
        }
        messageEditorScope?.unsavedText = { edit.text.utf8.elementsEqual(edit.original.utf8) ? nil : edit.text }
        parkedMessageEdit = edit
        return true
    }
    func resumeMessageEditing(owner: UUID, unsavedText: @escaping () -> String?) {
        guard activeMessageEditor == owner else { return }
        messageEditorScope?.unsavedText = unsavedText
    }
    func recoverMessageEdit(owner: UUID, text: String) {
        guard activeMessageEditor == owner, let scope = messageEditorScope, !text.isEmpty,
              scope.account == accountGeneration, scope.encryption == encryptionGeneration else { return }
        let recovery = RecoveredThreadEdit(id: .edit(scope.id), channelID: scope.channel, encrypted: scope.encrypted,
                                           text: text, threadClosed: scope.thread != nil)
        if !recoveredThreadEdits.contains(where: { $0.id == recovery.id }) { recoveredThreadEdits.append(recovery) }
    }
    /// For anything but the person's own choice that ends the open editor.
    private func recoverUnsavedEdit() {
        guard let owner = activeMessageEditor, let text = messageEditorScope?.unsavedText?() else { return }
        recoverMessageEdit(owner: owner, text: text)
    }
    /// A refresh no longer has the message being edited. The editor stays if the server left it out, and otherwise only its text does.
    private func keepEditorOfMissingMessage(among loaded: [ChatPost], inThread: Bool, checked: (Int64) -> Bool) {
        guard let scope = messageEditorScope, !scope.sourceDeleted, (scope.thread != nil) == inThread, scope.post != threadRoot?.id,
              (inThread ? replies : posts).contains(where: { $0.id == scope.post }), !loaded.contains(where: { $0.id == scope.post }) else { return }
        if checked(scope.post) { messageEditorScope?.sourceDeleted = true; return }
        recoverUnsavedEdit()
        activeMessageEditor = nil; messageEditorScope = nil
    }
    /// Whether the message being edited is shown in the thread, not in the conversation beside it.
    var isEditingInThread: Bool { messageEditorScope?.thread != nil }
    func messageEditorSession(owner:UUID)->UUID? { activeMessageEditor == owner ? messageEditorScope?.id : nil }

    struct MessageEditReview: Identifiable {
        let id: UUID
        let owner: UUID
        fileprivate let version: ChatMessageEditBaseline
    }

    private func message(_ post: ChatPost, in channel: ChatChannel, reads text: String?) -> Bool {
        guard let text, let current = try? encryption.message(post.message, channel: channel) else { return false }
        return current.utf8.elementsEqual(text.utf8)
    }

    private func changedEditSource(owner: UUID) -> ChatPost? {
        guard activeMessageEditor == owner, let scope = messageEditorScope, !scope.sourceDeleted,
              scope.account == accountGeneration, scope.encryption == encryptionGeneration,
              let channel = selectedChannel, channel.id == scope.channel, channel.encrypted == scope.encrypted,
              channel.channel_key_enc == scope.key, scope.thread == nil || threadRoot?.id == scope.thread,
              let source = readerPost(for: scope.original), source.file_props?.is_snippet != true,
              canEditOrDeleteMessage(source), scope.baseline.matchesIdentity(source),
              !scope.baseline.matches(source), !message(source, in: channel, reads: scope.sentText) else { return nil }
        return source
    }

    /// Going back to the original text must then be saved too.
    func editMayHaveBeenSaved(owner: UUID) -> Bool { activeMessageEditor == owner && messageEditorScope?.sentText != nil }

    func reviewUpdatedMessage(owner: UUID) -> MessageEditReview? {
        guard let source = changedEditSource(owner: owner), let scope = messageEditorScope else { return nil }
        return MessageEditReview(id: scope.id, owner: owner, version: ChatMessageEditBaseline(source))
    }

    func reviewedMessageText(_ review: MessageEditReview) -> String? {
        guard messageEditorScope?.id == review.id, let source = changedEditSource(owner: review.owner),
              review.version.matches(source), let channel = selectedChannel else { return nil }
        return try? encryption.message(source.message, channel: channel)
    }

    /// The review changes only the editor's starting version. Save still performs its own NAS preflight.
    func continueEdit(after review: MessageEditReview) -> String? {
        guard let text = reviewedMessageText(review), var scope = messageEditorScope,
              let source = readerPost(for: scope.original) else { return nil }
        objectWillChange.send()
        scope.original = source
        scope.baseline = review.version
        messageEditorScope = scope
        if messageEditErrorSession == scope.id { error = nil }
        return text
    }
    var canComposeInThread: Bool { !sending && threadIsWritable }
    private var threadIsWritable: Bool {
        canInteract && selectedConversationIsWritable && !isEditingMessage
            && threadRoot.map { $0.channel_id == selection && canRead($0.channel_id)
                && ($0.delete_at ?? 0) == 0 && !deletedPostIDs.contains($0.id) } == true
    }
    var canReply: Bool {
        !preparingComposerAttachment && attachmentBatch == nil && threadIsWritable && acceptsSubmission(replyDraft) && ChatMessageText.isAllowed(replyDraft) && !replyDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
    @Published var sending = false { didSet { if oldValue, !sending, error == Self.filesWaitForMessage { error = nil } } }
    private static var filesWaitForMessage: String { NativeLocalizedStrings.text("Wait until your message has been sent, then add the files again.") }
    @Published var uploading = false { didSet { if uploading && !oldValue { uploadStopApproved = false } } }
    /// Set once the user agrees to quit during this upload, because quitting is reviewed twice.
    var uploadStopApproved = false
    /// The same, for the text that would be lost.
    var textLossApproved: Set<Int> = []
    /// The same, for the downloads that were running when the person was asked.
    var downloadStopApproved: Set<UUID> = []
    /// The picture being read for the clipboard. A newer copy takes its place.
    @Published var imageCopy: (id: UUID, postID: Int64)?
    @Published private(set) var uploadProgress: ChatUploadProgress?
    var notificationStatus:String { notifications.status }
    var notificationHasStatusNotice:Bool { notifications.hasStatusNotice }
    @Published var notificationsEnabled = false { didSet { updateDockBadge() } }
    /// The person wants notifications here, but macOS does not allow them.
    @Published private(set) var notificationsBlocked = false
    /// macOS shows its question outside this window and may wait for the answer for a long time.
    @Published private(set) var notificationsAwaitMacOS = false
    @Published private var notificationDiagnosticState = NativeNotificationDiagnostic.noEvents
    var notificationDiagnostic:String { notifications.diagnosticText(notificationDiagnosticState) }
    private var notificationEventCount = 0
    private var incomingPostCount = 0
    private var notificationToggleID: UUID?
    let snooze = NativeSnoozeState()
    private let notifications:NativeChatNotifications
    private let notificationDefaults:UserDefaults?
    private(set) var windowIsActive = false
    private var windowIsVisible = false
    private var visibleChannelID: Int64?
    private var visibleThreadTarget: ChatThreadReadState.Target?
    var notificationVisibleLocation: (channelID: Int64, threadID: Int64?)? { visibleLocation(inThread: true) ?? visibleLocation(inThread: false) }

    /// A thread is shown beside its conversation, so both can be read at the same time.
    func visibleLocation(inThread: Bool) -> (channelID: Int64, threadID: Int64?)? {
        guard canInteract, imageViewerPost == nil,!documentPreviewIsPresented, !conversationLibraryVisible,attachmentBatch == nil,!preparingComposerAttachment,attachmentBatch == nil else { return nil }
        if inThread {
            guard let target = visibleThreadTarget, !loadingThread, !threadViewingContext,
                  threadRoot?.id == target.rootID, selection == target.channelID, canRead(target.channelID) else { return nil }
            return (target.channelID, target.rootID)
        }
        guard !pageEndsEarly, !loadingHistory,
              let channel = visibleChannelID, selection == channel, canRead(channel) else { return nil }
        return (channel, nil)
    }
    @Published private(set) var hidesLinkPreviews = true {
        didSet { if hidesLinkPreviews && !oldValue { cancelInlineLinkPreviews() } }
    }
    @Published private(set) var allowsReadStatus = false
    /// Replaced by each settings read or live update. Unknown until the server answers.
    @Published private(set) var serverPolicy = ChatServerPolicy.unknown
    private var messageControlTimer: Timer?
    @Published private var messageEditPolicy: ChatMessageEditPolicy? {
        didSet {
            messageControlTimer?.invalidate(); messageControlTimer = nil
            // A time limit counts on the server's clock.
            if messageEditPolicy.map({ $0.minutes > 0 }) == true, scheduleClock == nil { Task { [weak self] in await self?.loadSchedulingClock() } }
        }
    }
    let stickers = NativeStickerAssets()
    private var displaySettingsRevision = UUID()
    private var linkPreviewGeneration = UUID()
    private var linkPreviewTasks: [UUID: Task<Data, Error>] = [:]
    private var libraryLinkImageTasks: [UUID: Task<Data, Error>] = [:]
    // NSCache owns the actual keys. Track their identities weakly so hiding inline
    // cards can evict just those entries without extending their cache lifetime.
    private let inlinePreviewCacheKeys = NSHashTable<NSString>(options: [.weakMemory, .objectPointerPersonality])
    #if DEBUG
    // Post/type counters only; never retain preview destinations or message data.
    private var debugLinkPreviewEvents:[String:[String:Int]] = [:]
    private var debugLinkPreviewEventOrder:[String] = []
    private static let debugLinkPreviewEventNames = ["cache_hit","start","transport_return","caller_cancelled","stale_scope","not_authorized","decode_failure","cache_admit","transfer_failure"]
    func debugLinkPreviewCounts(postID:Int64,asset:ChatLinkPreviewAsset)->[String:Int] {
        let stored = debugLinkPreviewEvents["\(postID):\(asset.rawValue)"] ?? [:]
        return Dictionary(uniqueKeysWithValues:Self.debugLinkPreviewEventNames.map { ($0,stored[$0] ?? 0) })
    }
    private func debugRecordLinkPreview(_ event:String,postID:Int64,asset:ChatLinkPreviewAsset,revision:UUID? = nil) {
        // A receipt from a cancelled old reader/account cannot repopulate the
        // freshly reset diagnostic namespace after cancellation/sign-out.
        guard revision == nil || revision == linkPreviewGeneration else { return }
        let key = "\(postID):\(asset.rawValue)"
        if debugLinkPreviewEvents[key] == nil {
            if debugLinkPreviewEventOrder.count >= 256 {
                debugLinkPreviewEvents[debugLinkPreviewEventOrder.removeFirst()] = nil
            }
            debugLinkPreviewEventOrder.append(key);debugLinkPreviewEvents[key] = [:]
        }
        debugLinkPreviewEvents[key,default:[:]][event,default:0] += 1
    }
    #endif
    @MainActor
    final class DocumentSession {
        fileprivate(set) var post: ChatPost
        fileprivate(set) var content: NativeDocumentContent?
        fileprivate(set) var loading = true
        fileprivate(set) var error: String?
        fileprivate(set) var owner: UUID?
        fileprivate(set) var retryState: NativeMediaPlayback.RetryState
        fileprivate var task: Task<Void, Never>?
        fileprivate var sequentialMedia: ChatSequentialMediaRead?
        fileprivate var requestID: UUID?
        fileprivate var inline: Bool
        fileprivate let source: AttachmentIdentity?

        fileprivate init(post: ChatPost, inline: Bool, source: AttachmentIdentity?, state: NativeMediaPlayback.RetryState) {
            self.post = post
            self.inline = inline
            self.source = source
            self.retryState = state
        }

        deinit { sequentialMedia?.cancel() }

        var isPlaying: Bool {
            if case .media(let playback) = content { return playback.player.rate != 0 }
            return false
        }

        fileprivate func dispose() {
            requestID = nil
            task?.cancel()
            task = nil
            sequentialMedia?.cancel()
            sequentialMedia = nil
            content?.dispose()
            content = nil
        }
    }

    @Published private var documentSession: DocumentSession?
    private var otherRecordings: [Int64: DocumentSession] = [:]
    var documentPreviewPost: ChatPost? { documentSession?.post }
    @Published private(set) var collectionDocumentOwner:UUID?
    @Published private(set) var searchDocumentOwner:UUID?
    private var searchDocumentSource:(postID:Int64,channelID:Int64)?
    private var collectionDocumentSource:(postID:Int64,channelID:Int64)?
    var documentPreviewInlineAudio: Bool { documentSession?.inline == true }
    var inlineAudioOwnerID: UUID? { documentSession?.owner }
    var documentPreviewIsPresented: Bool { documentPreviewPost != nil && !documentPreviewInlineAudio }
    var inlineAudioPostID: Int64? { documentPreviewInlineAudio ? documentPreviewPost?.id : nil }
    struct RecordingProgress {
        let source: AttachmentIdentity
        let state: NativeMediaPlayback.RetryState
        let duration: Double?
    }
    private var recordingProgress: [Int64: RecordingProgress] = [:]
    var documentPreviewContent: NativeDocumentContent? { documentSession?.content }
    var documentPreviewLoading: Bool { documentSession?.loading == true }
    var documentPreviewError: String? { documentSession?.error }
    var documentPreviewTask: Task<Void, Never>? { documentSession?.task }
    @Published private(set) var imageViewerPost: ChatPost?
    @Published private(set) var imageViewerImage: NSImage?
    @Published private(set) var imageViewerFrameCount = 1
    enum ImageViewerQuality { case preview, original, limitedPreview }
    @Published private(set) var imageViewerQuality = ImageViewerQuality.preview
    var imageViewerOriginal: Bool { imageViewerQuality == .original }
    @Published private(set) var imageViewerLoading = false
    @Published private(set) var imageViewerError: String?
    private(set) var imageViewerTask: Task<Void, Never>?
    private var imageViewerRequestID: UUID?
    private var imageViewerRequestedOriginal = false
    @Published private var imageViewerPosts: [ChatPost] = []
    private var imageViewerUpdates: [Int64: ChatPost] = [:]
    private var galleryDeletedByChannel: [Int64: Set<Int64>] = [:]
    @Published private(set) var searchImageOwner:UUID?
    private var searchImageInCollection = false
    @Published private(set) var imageHistoryLoading = false
    @Published private(set) var imageHistoryError: String?
    private(set) var imageHistoryTask: Task<Void,Never>?
    private var imageHistoryRequestID: UUID?
    private var imageHistoryAdvanceFrom: Int64?
    private var imageHistoryChannelID: Int64?
    private var imageHistoryThreadID: Int64?
    private var imageHistoryHasWindow = false
    private var imageHistoryArrivals: [Int64: ChatPost] = [:]
    private var imageHistoryHasOlder = false
    private var imageHistoryHasNewer = false
    private var imageHistoryRetryDirection = ChatImageHistoryDirection.around
    private var imageLibraryLoader: (() async throws -> ChatLibraryImagePage)?
    private var imageLibraryHasMore = false
    @Published var downloading: Set<Int64> = []
    @Published private(set) var checkingDownloadFiles = false
    @Published private(set) var downloadStateRevision = 0
    var visits = NativeConversationVisits()
    @Published private var notificationReplies: [(id: UUID, destination: ChatNotificationDestination, text: String, date: Date)] = []
    /// Replies returned as drafts when a connection ended. Their notices appear after the next sign-in, however many tries that takes.
    private var unsentReplies: [(destination: ChatNotificationDestination, reason: String)] = []
    /// macOS opened the app for a reply, but the server cannot be reached yet.
    var notificationReplyWaits: Bool { !connected && !notificationReplies.isEmpty }
    @Published var showDesktopSettings = false
    @Published var settingsCategory = NativeSettingsCategory.general
    func openSettings(_ category: NativeSettingsCategory) { settingsCategory = category; showDesktopSettings = true }
    let encryptionSetupRequests = PassthroughSubject<Void, Never>()
    let menuCommands = PassthroughSubject<NativeMenuCommand, Never>()
    /// Someone asked for the thread that is already open, so its reply box takes the keyboard again.
    let threadFocusRequests = PassthroughSubject<Void, Never>()
    /// The person chose the conversation that is already open, so its message box takes the keyboard.
    let conversationFocusRequests = PassthroughSubject<Void, Never>()
    private func chooseOpenConversation() { movedByApp = false; conversationFocusRequests.send() }
    @Published private(set) var downloadHistory: [ChatDownloadRecord] = []
    let emojiPreferences: ChatEmojiPreferences
    private(set) lazy var emojiRecentSync = ChatEmojiRecentSync(preferences:emojiPreferences)
    let downloadPreferences: ChatDownloadPreferences
    let savedFileOpening = ChatSavedFileOpening()
    private let savedFileOpenPrompt = NativeSavedFileOpenPrompt()
    private struct SavedFileOpenContext {
        let id: UUID
        let record: ChatDownloadRecord
        let keyEnvelope: String?
    }
    private var savedFileOpenContext: SavedFileOpenContext?
    enum AttachmentSource { case current(ChatPost), archive(ChatArchiveKind, String, ChatArchive, ChatPost) }
    private var originalWindows: [UUID: NativeOriginalAttachmentWindow] = [:]
    let archiveWindows = NativeArchiveWindows()
    private var downloadSources: [UUID: AttachmentSource] = [:]
    private var activeDownloads: [Int64: ChatDownloadRecord] = [:]
    let aggregateDownloadProgress = CurrentValueSubject<Double?, Never>(nil)
    private var downloadPanels: [Int64: NSSavePanel] = [:]
    private var downloadTasks: [Int64: (encrypted: Bool, task: Task<Void, Error>)] = [:]
    private struct ComposerAttachmentContext {
        let channelID:Int64;let rootID:Int64?;let encrypted:Bool;let keyEnvelope:String?
    }
    #if DEBUG
    @Published var conversationFileDropDiagnostic = "No drop event"
    #endif
    @Published private(set) var preparingComposerAttachment = false
    @Published private(set) var capturingScreenshot = false
    private(set) var composerAttachmentTask:Task<Void,Never>?
    private var composerAttachmentRequestID:UUID?
    private var composerAttachmentContext:ComposerAttachmentContext?
    private var generatedComposerFiles:Set<URL> = []
    private var attachmentPicker: (panel: NSOpenPanel, context: ComposerAttachmentContext)?
    @Published private(set) var attachmentBatch:NativeAttachmentBatch? {
        didSet {
            if oldValue !== attachmentBatch { cancelAttachmentPicker() }
            if oldValue != nil, attachmentBatch == nil { resumeWaitingNotification() }
        }
    }
    @Published var unfinishedEditors: [UUID: NativeUnfinishedWork] = [:]
    private var attachmentBatchSession:Int?
    private(set) lazy var uploads = NativeUploadQueue(jobsChanged: { [weak self] in self?.uploadsChanged() },
                                                      ended: { [weak self] batch, state in self?.uploadEnded(batch, state) })
    @Published var threadRoot: ChatPost? {
        didSet {
            // A fresh copy of the open thread's header must not close a snippet of the main conversation.
            if let pastedSnippet, pastedSnippet.rootID != threadRoot?.id,
               pastedSnippet.rootID != nil || threadRoot != nil && threadRoot?.id != oldValue?.id { self.pastedSnippet = nil }
            if let root = slashCommandRequest?.rootID, root != threadRoot?.id { dismissSlashCommands() }
            if threadRoot?.id != oldValue?.id { composerEditRequest = nil }
            if let pendingRoot = attachmentPicker?.context.rootID, pendingRoot != threadRoot?.id { cancelAttachmentPicker() }
            if let root = threadRoot { threadDraftChannelIDs[root.id] = root.channel_id; threadEndedByItself = false }
            reconcileReaderDocument()
        }
    }
    @Published var replies: [ChatPost] = [] { didSet { reconcileReaderDocument(); noteDeliveredMessages(in: replies); checkParkedMessageEdit() } }
    @Published var loadingThread = false {
        didSet {
            guard oldValue, !loadingThread, let root = replyAwaitsLatestPage else { return }
            replyAwaitsLatestPage = nil
            Task { returnToLatestAfterReply(in: root) }
        }
    }
    /// The thread in which the reader sent a reply while another page was still loading.
    private var replyAwaitsLatestPage: Int64?
    /// Replies may be missing: the first page has not arrived, or the thread was not read again after a gap. It is not marked read meanwhile.
    @Published private(set) var threadIncomplete = false {
        didSet {
            guard threadIncomplete else { threadRefreshBoundary = nil; return }
            visibleThreadTarget = nil; threadReadState?.update(nil)
        }
    }
    /// The last reply before that gap. Live replies may already follow it.
    private var threadRefreshBoundary: Int64?
    @Published var canLoadOlderReplies = false
    @Published var canLoadNewerReplies = false
    @Published var threadViewingContext = false
    private var confirmedReplyPage: UUID?
    var openThreadReplyCount: Int? {
        guard let root = threadRoot else { return nil }
        if let count = root.comment_count, count >= 0 { return count }
        // Without a server total, only a complete, successfully loaded history can supply one.
        guard confirmedReplyPage == nativeThreadViewportToken, !loadingThread, !threadViewingContext,
              !canLoadOlderReplies, !canLoadNewerReplies,
              error == nil, threadContextIssue == nil else { return nil }
        return Set(replies.lazy.filter {
            $0.channel_id == root.channel_id && $0.thread_id == root.id && $0.isReply &&
                !$0.hasDeletedSource(in: self.deletedPostIDs)
        }.map(\.id)).count
    }
    var showsEmptyThread: Bool {
        timelinePosts(inThread: true).isEmpty && !loadingThread && !threadIncomplete && error == nil && threadContextIssue == nil
            && !canLoadOlderReplies && !canLoadNewerReplies
    }
    private(set) var nativeThreadViewportToken = UUID()
    private var threadViewport:(postID:Int64,atBottom:Bool)?
    private var threadRecoveryAnchor:Int64?
    private var threadRefreshRequestID:UUID?
    // A confirmed deletion can remove every displayed reply while the NAS still
    // uses their IDs as cursors into older pages.
    private var earliestLoadedReplyID: Int64?
    private var threadReadRevision = UUID()
    private var requestedThreadReplyID: Int64?
    private enum ThreadLookupFailure { case openingPage, exactReply }
    private var threadLookupFailure: ThreadLookupFailure?
    enum ThreadContextIssue {
        case unavailable, lookupFailed
    }
    var threadContextIssue: ThreadContextIssue? {
        guard threadViewingContext, threadRoot != nil, let target = requestedThreadReplyID else { return nil }
        if let reply = replies.first(where:{ $0.id == target }) {
            return (reply.delete_at ?? 0) > 0 ? .unavailable : nil
        }
        return threadLookupFailure != nil && !deletedPostIDs.contains(target) ? .lookupFailed : .unavailable
    }
    func retryThreadContext(reader: UUID) async {
        guard reader == nativeThreadViewportToken, !loadingThread, !isEditingMessage, threadContextIssue == .lookupFailed,
              let root = threadRoot, let target = requestedThreadReplyID, let api = client,
              let channel = selectedChannel, root.channel_id == channel.id, channel.is_joined != false, canRead(channel.id) else { return }
        await loadThreadOpeningPage(root,around:target,channel:channel,api:api,mode:threadLookupFailure == .exactReply ? .retryExact : .open)
    }
    func returnToLatestThreadReplies(reader: UUID) async {
        guard reader == nativeThreadViewportToken, threadViewingContext, !loadingThread,
              !isEditingMessage, !preparingComposerAttachment, attachmentBatch == nil,
              let root = threadRoot, let channel = selectedChannel, root.channel_id == channel.id,
              channel.is_joined != false, canRead(channel.id), let api = client else { return }
        discardPendingNavigation(keepingHeld: true)
        await loadThreadOpeningPage(root, around: nil, channel: channel, api: api, mode: .returnToLatest)
    }
    @Published private(set) var latestThreadPageFailed = false

    var nativeThreadScrollPostID:Int64?
    @Published private(set) var expandedThreadMessages: Set<Int64> = []

    func threadExcerptLines(for post: ChatPost) -> Int? {
        guard let root = threadRoot, post.channel_id == root.channel_id,
              post.id == root.id || post.thread_id == root.id,
              !expandedThreadMessages.contains(post.id),
              requestedThreadReplyID != post.id else { return nil }
        return post.id == root.id && post.type != "file" ? 8 : 2
    }

    func expandThreadMessage(_ post: ChatPost, reader: UUID) {
        guard nativeThreadViewportToken == reader, threadExcerptLines(for: post) != nil else { return }
        expandedThreadMessages.insert(post.id)
    }

    private var threadGeneration = 0 {
        didSet {
            latestThreadPageFailed = false
            pendingThreadCreations.removeAll()
            nativeThreadViewportToken = UUID()
            if !expandedThreadMessages.isEmpty { expandedThreadMessages.removeAll() }
        }
    }
    private var encryptedDraftChannels: Set<Int64> = []
    private var encryptedDraftThreads: Set<Int64> = []
    @Published var threadDrafts: [Int64: String] = [:] {
        didSet {
            if let root = composerEditRequest?.rootID, threadDrafts[root]?.isEmpty == false { composerEditRequest = nil }
            reviewDeliveryChecks(current: threadDrafts, inThreads: true)
            if oldValue.contains(where: { !$0.value.isEmpty && (threadDrafts[$0.key] ?? "").isEmpty }) { flushRecoverableDrafts() }
            else { persistRecoverableDrafts() }
        }
    }
    var userID: Int64? { currentUserID }
    var canInteract: Bool { connected && liveStatus == .live && !selectedBotInteractionBlocked && !(selection.map { pendingChannelClosures[$0] != nil || knownClosedChannelIDs.contains($0) } ?? false) }
    var canRevokeSession: Bool { connected && account?.importedFromOfficialApp == false }
    var replyDraft: String {
        get { threadRoot.flatMap { threadDrafts[$0.id] } ?? "" }
        set { if let root = threadRoot {
            threadDrafts[root.id] = newValue
            if channels.first(where: { $0.id == root.channel_id })?.encrypted != false {
                encryptedDraftThreads.insert(root.id)
            }
        } }
    }
    @Published var drafts: [Int64: String] = [:] {
        didSet {
            if let request = composerEditRequest, request.rootID == nil, drafts[request.channelID]?.isEmpty == false { composerEditRequest = nil }
            reviewDeliveryChecks(current: drafts, inThreads: false)
            if oldValue.contains(where: { !$0.value.isEmpty && (drafts[$0.key] ?? "").isEmpty }) { flushRecoverableDrafts() }
            else { persistRecoverableDrafts() }
        }
    }
    @Published private(set) var draftRecoveryNotice: String?
    private let draftStore: NativeDraftStore?
    private var draftSaveTask: Task<Void, Never>?
    private var restoringDrafts = false
    /// The drafts that were on this Mac's disk after the last save.
    private var savedDraftKeys: Set<String> = []
    /// Text in encrypted conversations that locked by themselves. It stays in memory only, and returns after unlocking.
    private var lockedDrafts: [NativeDeliveryChecks.Place: (text: String, attempt: NativeDeliveryChecks.Attempt?)] = [:]
    /// Threads whose first message was looked for once, because a draft was written there.
    private var checkedDraftThreads: Set<Int64> = []
    private(set) var threadDraftChannelIDs: [Int64: Int64] = [:]
    @Published var pollDrafts:[Int64:ChatPollDraft] = [:]
    @Published var pollAttachments:[Int64:ChatPollAttachment] = [:]
    @Published var pollAttachmentOwner:UUID?
    @Published var pastedSnippet: NativePastedSnippet? {
        didSet { if oldValue != nil, pastedSnippet == nil { resumeWaitingNotification() } }
    }
    @Published var snippetDrafts:[String:NativeSnippetDraft] = [:]
    var longMessageSnippetDrafts:[String:NativeSnippetDraft] = [:]
    @Published var scheduleDrafts:[Int64:ChatScheduleDraft] = [:]
    @Published private var independentScheduleDrafts: [Int64: ChatScheduleDraft] = [:]

    @Published private(set) var scheduledEditAttempts: [Int64: [Int64: ChatScheduledEditAttempt]] = [:]

    func discardScheduledEdit(_ attempt: ChatScheduledEditAttempt, channelID: Int64) {
        guard scheduledEditAttempts[channelID]?[attempt.original.id]?.id == attempt.id else { return }
        scheduledEditAttempts[channelID]?[attempt.original.id] = nil
        if scheduledEditAttempts[channelID]?.isEmpty == true { scheduledEditAttempts[channelID] = nil }
    }

    func retainedScheduleDraft(channelID: Int64, entry: ChatScheduleEntry) -> ChatScheduleDraft? {
        entry == .messageDraft ? scheduleDrafts[channelID] : independentScheduleDrafts[channelID]
    }
    /// The kept draft for a window that opens now. One made from other composer text would schedule the wrong message.
    /// Words written only in that window move to the window that opens without a message.
    func scheduleDraftToContinue(channelID: Int64, entry: ChatScheduleEntry) -> ChatScheduleDraft? {
        guard entry == .messageDraft, let saved = scheduleDrafts[channelID] else { return retainedScheduleDraft(channelID: channelID, entry: entry) }
        let source = saved.sourceComposerText ?? ""
        if source.utf8.elementsEqual((drafts[channelID] ?? "").utf8) { return saved }
        if !saved.message.utf8.elementsEqual(source.utf8) {
            var other = independentScheduleDrafts[channelID] ?? ChatScheduleDraft(message: "", date: saved.date, delay: saved.delay)
            other.message += (other.message.isEmpty ? "" : "\n") + saved.message
            independentScheduleDrafts[channelID] = other
        }
        scheduleDrafts[channelID] = nil
        return nil
    }
    func retainScheduleDraft(_ draft: ChatScheduleDraft?, channelID: Int64, entry: ChatScheduleEntry) {
        switch entry {
        case .messageDraft: scheduleDrafts[channelID] = draft
        case .independent: independentScheduleDrafts[channelID] = draft
        }
    }
    @Published private var scheduleClock: ChatServerClock?
    var scheduleNow: Date { scheduleClock?.date() ?? Date() }

    private var pollClockRequestAccount: Int?
    func loadPollClockIfNeeded() async {
        let account = accountGeneration
        guard scheduleClock == nil, pollClockRequestAccount != account else { return }
        pollClockRequestAccount = account
        defer { if pollClockRequestAccount == account { pollClockRequestAccount = nil } }
        await loadSchedulingClock()
    }

    func loadSchedulingClock() async {
        guard connected, let api = client else { return }
        let previousOffset = scheduleClock?.offset
        let expected = connectionGeneration
        guard let clock = try? await api.serverClock(), !Task.isCancelled,
              expected == connectionGeneration, connected, !scheduleBusy, !reminderBusy,
              scheduleClock?.offset == previousOffset else { return }
        scheduleClock = clock
    }
    @Published private(set) var scheduleBusy = false
    @Published private(set) var pendingScheduledCreations:[Int64:ChatScheduledCreationIntent] = [:]
    @Published private(set) var scheduleCreationRecoveryError:String?
    @Published private(set) var pendingPollCreations:[Int64:ChatPollCreationIntent] = [:]
    @Published private(set) var pollCreationRecoveryError:String?
    private let pollCreationJournal:ChatPollCreationJournal
    private var pollCreationScope:String?
    private let scheduleCreationJournal:ChatScheduledCreationJournal
    private var scheduleCreationScope:String?
    @Published private(set) var reminderBusy = false
    @Published private(set) var hiddenConversationRoute = UUID()
    @Published private(set) var conversationOrganizationBusy = false
    @Published private(set) var unresolvedOrganization:Set<Int64> = []
    @Published private(set) var reminderRevision = UUID()
    /// Changes when any client adds, edits or removes a scheduled message.
    @Published private(set) var scheduleRevision = UUID()
    var accountGeneration:Int { connectionGeneration }
    @Published private(set) var pollRevision = 0
    var pollSessionGeneration:Int { connectionGeneration }
    @Published var deliveryChecks = NativeDeliveryChecks() {
        didSet { if oldValue.attempts != deliveryChecks.attempts { persistRecoverableDrafts() } }
    }
    @Published private(set) var launcherBusy = false
    @Published private(set) var launcherNeedsRefresh = false
    @Published private(set) var regionalSettingsBusy = false
    @Published private(set) var regionalSettingsNeedRefresh = false
    @Published private(set) var regionalDisplay:ChatRegionalDisplay?
    @Published private(set) var pairedDevicesBusy = false
    @Published private(set) var pairedDevicesNeedRefresh = false
    @Published private(set) var profileEditingBusy = false
    @Published private(set) var profileEditingNeedsRefresh = false
    @Published private(set) var manualPresenceBusy = false
    @Published private(set) var manualPresenceNeedsRefresh = false
    var manualAway:Bool? { directory.first(where:{ $0.user_id == currentUserID })?.user_props?.is_always_offline }
    @Published private(set) var nameSettings: ChatNameSettings? { didSet { rebuildDisplayNames() } }
    @Published private(set) var nameSettingsBusy = false
    @Published private(set) var nameSettingsNeedRefresh = false
    private var nameReadRevision = UUID()
    @Published private(set) var sidebarSettings: ChatSidebarSettings? {
        didSet { if oldValue != sidebarSettings { refreshSidebarAnchor() } }
    }
    @Published private(set) var sidebarSettingsBusy = false
    @Published private(set) var sidebarSettingsNeedRefresh = false
    private var sidebarAnchor: ChatSidebarAnchor?
    private var sidebarReadRevision = UUID()
    @Published private(set) var appearanceSettings: ChatAppearanceSettings?
    @Published private(set) var appearanceSettingsBusy = false
    @Published private(set) var appearanceSettingsNeedRefresh = false
    private var appearanceReadRevision = UUID()
    @Published private(set) var channelAlertsBusy = false
    @Published private(set) var channelAlertsNeedRefresh: Set<Int64> = []
    @Published private(set) var notificationPreferencesBusy = false
    @Published private(set) var notificationPreferencesNeedRefresh = false
    private var live: ChatLiveConnection?
    private var readState: ChatReadState?
    private var threadReadState: ChatThreadReadState?
    private let readLog = Logger(subsystem: "com.costwisegroup.synology-chat-native.api-preview", category: "native-read")
    private let deliveryLog = Logger(subsystem: "com.costwisegroup.synology-chat-native.api", category: "native-delivery")
    private(set) var deletedPostIDs: Set<Int64> = []
    private var sidebarRefreshTask: Task<Void, Never>?
    private var sidebarRefreshID: UUID?
    private var failedSidebarRefreshes = 0
    private var sidebarRetryID: UUID?
    @Published private var sidebarNotificationLookup: ChatNotificationDestination?
    private var sidebarRefreshAfterLookup = false
    private var sidebarReadStarted = false
    @Published private(set) var notificationLookupFailed = false
    var checkingNotificationConversation: Bool {
        sidebarNotificationLookup != nil && sidebarNotificationLookup == notificationRouting.pending
    }
    private(set) var eventTasks: [UUID: Task<Void, Never>] = [:]
    private var canonicalReadKeys: [Int64: UUID] = [:]
    private var historyReadUpdates: [UUID: [Int64: ChatPost]] = [:]
    private struct HistoryContentScope:Equatable {
        let account:Int,encryption:Int,channel:Int64
        let encrypted:Bool,key:String?,token:UUID
    }
    private var loadedHistoryContentScope:HistoryContentScope?
    /// True only when the server has confirmed that no earlier message exists.
    var isAtHistoryStart:Bool {
        guard !canLoadOlder,!viewingMessageContext,let channel = selectedChannel,canRead(channel.id) else { return false }
        return loadedHistoryContentScope == historyContentScope(channel)
    }
    private func historyContentScope(_ channel:ChatChannel)->HistoryContentScope {
        // Locking or unlocking changes nothing about the messages of an ordinary conversation.
        .init(account:accountGeneration,encryption:channel.encrypted ? encryptionGeneration : 0,channel:channel.id,
              encrypted:channel.encrypted,key:channel.channel_key_enc,token:historyViewportToken)
    }
    private var connectionGeneration = 0 {
        didSet {
            recentPages.removeAll()
            latestReplyCache.clear()
            retireOtherRecordings()
            recordingProgress.removeAll()
            snooze.reset()
            pastedSnippet = nil
            previousConversationID = nil; refusedLiveVersions = []; explainedBusyCode = nil
            if !sessionNotices.isEmpty { sessionNotices = [] }
            searchMemory.clear()
            for viewer in Array(originalWindows.values) { viewer.close() }
            archiveWindows.closeAll()
        }
    }
    private var currentUserID: Int64? { didSet { forgetTitles() } }
    private var draftIdentity: String?
    /// The server and account that are signed in.
    var signedInScope: String? { draftIdentity }
    var draft: String {
        get { selection.flatMap { drafts[$0] } ?? "" }
        set { if let selection {
            drafts[selection] = newValue
            if selectedChannel?.encrypted == true { encryptedDraftChannels.insert(selection) }
        } }
    }
    private func clearComposerDraft(ifUnchanged submitted: String, channelID: Int64, rootID: Int64?) {
        if let rootID {
            if threadDrafts[rootID]?.utf8.elementsEqual(submitted.utf8) == true { threadDrafts[rootID] = "" }
        } else if drafts[channelID]?.utf8.elementsEqual(submitted.utf8) == true {
            drafts[channelID] = ""
        }
    }
    /// Submitted text that the server has not confirmed. The first is on its way and the others wait for it.
    struct PendingMessage: Identifiable {
        let id = UUID()
        let channelID: Int64
        let rootID: Int64?
        let text: String
        let encrypted: Bool
        let reader: UUID
        /// Set as the request leaves.
        var attempt: NativeDeliveryChecks.Attempt?
        /// An unconfirmed attempt to send the same text before. It stays open until a new request succeeds.
        var earlier: NativeDeliveryChecks.Attempt?
        /// Set for a reply written in a notification, whose writer may not be looking at this window.
        var notification: ChatNotificationDestination?
        /// Notices about text that this message contains. They end when it is delivered.
        var settles: Set<UUID> = []
        var place: NativeDeliveryChecks.Place { .init(channelID: channelID, rootID: rootID) }
        func text(before newer: String) -> String {
            newer.isEmpty ? text : text + (text.hasSuffix("\n") ? "" : "\n") + newer
        }
    }
    private(set) var pendingMessages: [PendingMessage] = [] {
        didSet { if pendingMessages.count < oldValue.count { flushRecoverableDrafts() } }
    }
    private var textDelivery: Int?
    private var deliveringText: Bool { sending && textDelivery == connectionGeneration }
    /// Text written while a message is on its way can be submitted too, but a command needs its review first.
    private func acceptsSubmission(_ text: String) -> Bool { !sending || (deliveringText && !startsCommand(text)) }
    /// Text such as "/usr/local" names no command and is sent like any other text.
    private func startsCommand(_ text: String) -> Bool {
        guard let name = ChatSlashSyntax.name(text) else { return false }
        return ChatSlashSyntax.isComplete(text) || availableSlashCommands.contains { $0.name == name }
    }
    /// Messages can still be sent while a submitted command waits for its answer.
    private func slashAllowsSubmission(_ text: String) -> Bool { !slashBusy || (submittedSlashCommand != nil && !startsCommand(text)) }
    struct ReturnedComposerText {
        let channelID: Int64
        let rootID: Int64?
        let length: Int
        let before: String
    }
    let returnedComposerText = PassthroughSubject<ReturnedComposerText, Never>()
    var canSend: Bool {
        canInteract && selectedConversationIsWritable && slashAllowsSubmission(draft) && slashCommandRequest == nil && attachmentBatch == nil && !preparingComposerAttachment && !isEditingMessage && acceptsSubmission(draft) && !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && ChatMessageText.isAllowed(draft)
            && selectedChannel.map({ canRead($0.id) }) == true
    }
    private var encryptionGeneration = 0 {
        didSet {
            latestReplyCache.clear()
            if selectedChannel?.encrypted == true { retireOtherRecordings(); recordingProgress.removeAll() }
            thumbnailReadGeneration += 1
            if messageEditorScope?.encrypted == false { messageEditorScope?.encryption = encryptionGeneration }
            for viewer in Array(originalWindows.values) { viewer.checkAccess() }
        }
    }
    private var encryptedPreviewTasks: [UUID: Task<Data, Error>] = [:]
    @Published private var thumbnailReadGeneration = 0
    var linkPictureGeneration: Int { thumbnailReadGeneration }
    private var thumbnailLoads: [ThumbnailRequest: Task<NSImage?, Never>] = [:]
    // Decoded XL stills only. Originals, encrypted files and animation frames stay out.
    private let galleryPreviews: NSCache<NSObject, NSImage> = {
        let cache = NSCache<NSObject, NSImage>()
        cache.countLimit = 8
        cache.totalCostLimit = 64 * 1024 * 1024
        return cache
    }()
    private let thumbnailCache: NSCache<NSObject, NSImage> = {
        let cache = NSCache<NSObject, NSImage>()
        cache.countLimit = 96
        cache.totalCostLimit = 32 * 1024 * 1024
        return cache
    }()
    private var client: ChatAPIClient?
    private var account: ChatAccount?
    @Published var accountDisplay = ""
    private(set) var historyTask: Task<Void, Never>?
    private var generation = 0

    private let restoreNotificationPreference: Bool
    private let makeClient: (ChatSession) throws -> ChatAPIClient
    private let makeLiveConnection: @MainActor (ChatSession, String) -> ChatLiveConnection
    private let encryption: ChatEncryptionSession
    @Published private(set) var encryptionUnlocked = false { didSet { if encryptionUnlocked { dismissNotices(.encryptionKey) } } }
    init(client: ChatAPIClient? = nil, restoreNotificationPreference: Bool = true, encryption: ChatEncryptionSession? = nil,
         makeClient: @escaping (ChatSession) throws -> ChatAPIClient = { try ChatAPIClient(session: $0) },
         makeLiveConnection: @escaping @MainActor (ChatSession, String) -> ChatLiveConnection = { ChatLiveConnection(session: $0, version: $1, sleepNotifications: NSWorkspace.shared.notificationCenter) },
         channelActionJournal:ChatChannelActionJournal? = nil, botSubscriptionJournal: ChatBotSubscriptionJournal? = nil, conversationStartJournal: ChatConversationStartJournal? = nil, downloadPreferences: ChatDownloadPreferences? = nil, emojiPreferences: ChatEmojiPreferences? = nil, draftStore: NativeDraftStore? = nil, guestJournal: ChatGuestActionJournal? = nil, encryptionJournal: ChatEncryptionWriteJournal? = nil, archiveDeletionJournal: ChatArchiveDeletionJournal? = nil, managementConnectionID: (() -> String?)? = nil, botActionJournal: ChatBotActionJournal? = nil, slashActionJournal:ChatSlashActionJournal? = nil,promotionJournal:ChatChannelPromotionJournal? = nil,forwardJournal:ChatForwardJournal? = nil,invitationJournal:ChatChannelInvitationJournal? = nil,encryptedCreationJournal:ChatEncryptedCreationJournal? = nil,encryptedConversationJournal:ChatEncryptedConversationJournal? = nil,webhookActionJournal:ChatWebhookActionJournal? = nil,scheduleCreationJournal:ChatScheduledCreationJournal? = nil,pollCreationJournal:ChatPollCreationJournal? = nil,calendarCreationJournal:ChatCalendarCreationJournal? = nil,notifications:NativeChatNotifications? = nil,notificationDefaults:UserDefaults? = .standard,lastConversations:NativeLastConversations? = nil,sessionRestore:NativeSessionRestore? = nil) {
        self.client = client
        self.sessionRestore = sessionRestore ?? NativeSessionRestore()
        self.notifications = notifications ?? NativeChatNotifications()
        self.notificationDefaults = notificationDefaults
        self.lastConversations = lastConversations
        self.draftStore = draftStore
        self.channelActionJournal = channelActionJournal ?? .init()
        self.guestManagement = ChatGuestManagement(journal: guestJournal)
        self.encryptionChanges = ChatEncryptionChangeCoordinator(journal: encryptionJournal)
        self.archiveDeletions = ChatArchiveDeletionCoordinator(journal: archiveDeletionJournal)
        self.managementConnectionIDProvider = managementConnectionID
        self.botSubscriptionJournal = botSubscriptionJournal ?? .init()
        self.botActionJournal = botActionJournal ?? .init()
        self.slashActionJournal = slashActionJournal ?? .init()
        self.webhookActionJournal = webhookActionJournal ?? .init()
        self.scheduleCreationJournal = scheduleCreationJournal ?? .init()
        self.pollCreationJournal = pollCreationJournal ?? .init()
        self.promotionJournal = promotionJournal ?? .init()
        self.calendarCreationJournal = calendarCreationJournal ?? .init()
        self.forwardJournal = forwardJournal ?? .init()
        self.invitationJournal = invitationJournal ?? .init()
        self.encryptedCreationJournal = encryptedCreationJournal ?? .init()
        self.conversationStartJournal = conversationStartJournal ?? .init()
        self.encryptedConversationJournal = encryptedConversationJournal ?? .init()
        self.downloadPreferences = downloadPreferences ?? .init()
        self.emojiPreferences = emojiPreferences ?? .init()
        self.encryption = encryption ?? ChatEncryptionSession()
        self.encryptionUnlocked = self.encryption.isUnlocked
        self.restoreNotificationPreference = restoreNotificationPreference
        self.makeClient = makeClient
        self.makeLiveConnection = makeLiveConnection
        stickers.attach(client);avatars.attach(client)
        searchMemory.follow(collectionChanges)
    }

    @Published private(set) var mentionNames: [Int64: String] = [:]
    private var profileMentionIDs: Set<Int64> = []
    private var exactMentions: ChatExactMentions?
    private var lastMentionMembership: (scope: MentionScope, ids: Set<Int64>)?
    private func refreshMentionNames(_ users: [ChatUser]) {
        profileMentionIDs = Set(users.lazy.filter(\.canViewProfile).map(\.user_id))
        exactMentions = ChatExactMentions(users)
        let current = Dictionary(users.map { user in
            if user.type != "bot", let username = user.username, !username.isEmpty { return (user.user_id, username) }
            return (user.user_id, ChatNameFormat.nickname.display(user))
        }, uniquingKeysWith: { first, _ in first })
        if mentionNames != current { mentionNames = current }
    }

    var selectedChannel: ChatChannel? { channels.first { $0.id == selection && !knownClosedChannelIDs.contains($0.id) && $0.is_closed != true } }
    func title(_ channel: ChatChannel) -> String {
        if let explicit = channel.defaultTitle { return explicit }
        if channel.type == "chatbot", let creator = channel.creator_id, let user = usersByID[creator] { return displayName(user) }
        if channel.type == "anonymous", let ids = channelMemberIDs[channel.id] {
            if let known = groupTitles[channel.id] { return known }
            let labels = ids.filter { $0 != currentUserID }.map { names[$0] ?? "User \($0)" }.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
            let title = labels.isEmpty ? "Conversation \(channel.id)" : labels.joined(separator: ", ")
            groupTitles[channel.id] = title
            return title
        }
        return channelNames[channel.id] ?? "Conversation \(channel.id)"
    }

    var encryptionKeyPair: ChatEncryptionKeyPair? { directory.first { $0.user_id == currentUserID }?.user_props?.key_pair }
    var hasEncryptionKeyPair: Bool { encryptionKeyPair?.isInitialized == true }

    var encryptionChangeBlockReason: String? {
        if sending || isEditingMessage || uploads.jobs.contains(where: { $0.batch.encrypted }) || downloadTasks.values.contains(where: { $0.encrypted }) {
            return NativeLocalizedStrings.text("Finish editing or transferring messages and encrypted files before changing encryption settings.")
        }
        if preparingComposerAttachment || attachmentBatch?.encrypted == true {
            return NativeLocalizedStrings.text("Finish or cancel the attachment review before changing encryption settings.")
        }
        if encryptedDraftChannels.contains(where: { !(drafts[$0] ?? "").isEmpty }) ||
            encryptedDraftThreads.contains(where: { !(threadDrafts[$0] ?? "").isEmpty }) || pendingMessages.contains(where: \.encrypted) {
            return NativeLocalizedStrings.text("Send or clear your encrypted drafts before changing encryption settings. Your drafts have been kept.")
        }
        return nil
    }
    private var encryptionManagementConnectionID: String? {
        if let managementConnectionIDProvider { return managementConnectionIDProvider() }
        return live?.connectionID
    }
    /// A newer directory read, often started by this account's own change, may already have replaced the
    /// keys. That result is never used: wait for the newer read and ask again.
    private func readEncryptionOwner(_ ownerID: Int64, using api: ChatAPIClient, epoch: Int) async throws -> ChatEncryptionOwnerState {
        for _ in 0..<3 {
            profileRefreshTask?.cancel(); profileRefreshTask = nil
            let revision = UUID(); profileRefreshID = revision
            let owner = try await api.encryptionOwnerState(userID: ownerID)
            try checkConversationSession(epoch)
            if profileRefreshID == revision { return owner }
            await profileRefreshTask?.value
            try checkConversationSession(epoch)
        }
        throw ChatTransferError(interfaceKey: "Your account details kept changing while your keys were being checked. Refresh to try again.")
    }
    func loadEncryptionManagement() async throws -> ChatEncryptionManagementSnapshot {
        guard connected, let api = client, let ownerID = currentUserID else { throw ChatAPIError.connection }
        if let reason = encryptionChangeBlockReason { throw ChatTransferError(message: reason) }
        let epoch = accountGeneration
        let owner = try await readEncryptionOwner(ownerID, using: api, epoch: epoch)
        if let reason = encryptionChangeBlockReason { throw ChatTransferError(message: reason) }
        guard directory.filter({ $0.user_id == ownerID }).count == 1,
              let index = directory.firstIndex(where: { $0.user_id == ownerID }) else { throw ChatAPIError.invalidResponse }
        let previous = encryptionKeyPair
        if previous?.public_key != owner.pair.public_key || previous?.private_key_enc != owner.pair.private_key_enc {
            explainKeyChange(from: previous, to: owner.pair)
            lockEncryption(reload: false, keepingText: true)
        }
        // A strict own-state read must not parse peers' private-key fields or
        // let an older in-flight profile request reinstall an obsolete pair.
        directory[index] = directory[index].replacingEncryptionPair(owner.pair)
        return .init(owner: owner, accountGeneration: epoch, connectionID: encryptionManagementConnectionID, accountScope: draftIdentity)
    }
    func changeEncryption(_ change: ChatEncryptionChange, original: ChatEncryptionManagementSnapshot) async throws -> ChatEncryptionManagementSnapshot {
        guard connected, original.accountGeneration == accountGeneration, original.owner.userID == currentUserID, let api = client else { throw ChatAPIError.connection }
        if let reason = encryptionChangeBlockReason { throw ChatTransferError(message: reason) }
        let epoch = accountGeneration, connection = encryptionManagementConnectionID,keyEpoch = encryptionGeneration
        let needsUnlockedKey:Bool
        if case .rewrapUnlocked = change { needsUnlockedKey = true } else { needsUnlockedKey = false }
        var issuedWrite = false
        // Check discovered support before saving an uncertainty receipt. This
        // prepares no key request and never sends it.
        _ = try api.requestForCall(api: "SYNO.Chat.User", method: change.method, version: change.version)
        func current() throws {
            try checkConversationSession(epoch)
            if let reason = encryptionChangeBlockReason { throw ChatTransferError(message: reason) }
            if !issuedWrite {
                if case .renew(let review) = change, review.keyGeneration != encryptionGeneration { throw CancellationError() }
                if needsUnlockedKey {
                    guard encryptionUnlocked,encryptionGeneration == keyEpoch,
                          encryption.matchesUnlockedPublicKey(original.owner.pair.public_key) else { throw ChatCryptoError.invalidKey }
                }
                guard let pair = encryptionKeyPair,
                      pair.public_key.utf8.elementsEqual(original.owner.pair.public_key.utf8),
                      pair.private_key_enc.utf8.elementsEqual(original.owner.pair.private_key_enc.utf8) else {
                    throw ChatTransferError(interfaceKey: "Encryption keys changed in another client. Refresh before continuing.")
                }
            }
            if change.requiresConnection, connection?.isEmpty != false || (connection?.utf8.count ?? 0) > 512 || connection != encryptionManagementConnectionID {
                throw ChatTransferError(interfaceKey: "The live connection changed. Refresh encryption status before continuing.")
            }
        }
        return try await encryptionChanges.perform(change, original: original, read: { [self] in
            try await loadEncryptionManagement()
        }, dispatch: { [self] plan, connectionID in
            issuedWrite = true
            lockEncryption(reload: false, keepingText: true)
            if plan.operation == .destructiveReset { try await api.applyEncryptionResetPlan(plan, connectionID: connectionID) }
            else if plan.operation == .keyRenewal { try await api.applyEncryptionRenewalPlan(plan, connectionID: connectionID) }
            else { try await api.applyEncryptionManagementPlan(plan, connectionID: connectionID) }
        }, makeUnlockedRewrap:{ [self] pair,password,confirmation in
            try encryption.rewrapUnlocked(pair,password:password,confirmation:confirmation)
        }, readRenewalInventory: { [self] expected in
            try await loadEncryptionRenewalInventory(expected: expected)
        }, check: current)
    }

    func prepareEncryptionRenewal(password: String) async throws -> ChatEncryptionRenewalReview {
        guard !encryptionChanges.busy, encryptionChanges.pending == nil, encryptionChanges.recoveryError == nil else { throw ChatAPIError.invalidResponse }
        let original = try await loadEncryptionManagement(), keyEpoch = encryptionGeneration
        guard original.connectionID?.isEmpty == false else { throw ChatTransferError(interfaceKey: "Reconnect live updates, then refresh before renewing encryption keys.") }
        let inventory = try await loadEncryptionRenewalInventory(expected: original)
        guard keyEpoch == encryptionGeneration else { throw CancellationError() }
        let plan = try ChatEncryptionManagement.renewalPlan(existing: original.owner.pair, oldPassword: password,
            password: password, confirmation: password, inventory: inventory)
        try unlockEncryption(password: password) // The old key is needed for its explicit recovery backup.
        return try .init(snapshot: original, inventory: inventory, plan: plan, accountLabel: accountDisplay, keyGeneration: encryptionGeneration,
                         omissions: renewalOmissions(plan, inventory: inventory))
    }

    func saveEncryptionRenewalBackup(_ review: ChatEncryptionRenewalReview, chooseDestination: (() async -> URL?)? = nil) async throws -> ChatEncryptionRenewalReview? {
        func current() throws {
            guard connected, review.keyGeneration == encryptionGeneration, review.snapshot.accountGeneration == accountGeneration,
                  review.snapshot.accountScope == draftIdentity, review.snapshot.owner.userID == currentUserID,
                  let pair = encryptionKeyPair,
                  ChatEncryptionWriteRecord.pairFingerprint(pair) == ChatEncryptionWriteRecord.pairFingerprint(review.plan.original) else { throw CancellationError() }
        }
        try current()
        let saved = try await saveEncryptionKey(chooseDestination: chooseDestination)
        try current()
        return saved ? review.afterSavingOldKeyBackup() : nil
    }

    private func loadEncryptionRenewalInventory(expected: ChatEncryptionManagementSnapshot) async throws -> ChatEncryptionManagement.Inventory {
        guard let api = client, connected, expected.accountGeneration == accountGeneration,
              expected.accountScope == draftIdentity, expected.owner.userID == currentUserID,
              expected.connectionID?.isEmpty == false, expected.connectionID == encryptionManagementConnectionID else { throw CancellationError() }
        if let reason = encryptionChangeBlockReason { throw ChatTransferError(message: reason) }
        let (inventory, updatedChannels) = try await api.encryptionRenewalInventory()
        let after = try await loadEncryptionManagement()
        guard after.accountGeneration == expected.accountGeneration, after.accountScope == expected.accountScope,
              after.owner == expected.owner, after.connectionID == expected.connectionID else { throw CancellationError() }
        channels = updatedChannels.filter { !knownClosedChannelIDs.contains($0.id) && $0.is_closed != true }
            .sorted { title($0).localizedCaseInsensitiveCompare(title($1)) == .orderedAscending }
        return inventory
    }

    func reconcileEncryptionChange(_ snapshot: ChatEncryptionManagementSnapshot) async throws {
        let inventory: ChatEncryptionManagement.Inventory?
        if encryptionChanges.pending?.kind == .renewal { inventory = try await loadEncryptionRenewalInventory(expected: snapshot) }
        else { inventory = nil }
        try encryptionChanges.reconcile(snapshot, inventory: inventory)
    }

    func unlockEncryption(password: String) throws {
        guard let pair = encryptionKeyPair else { throw ChatCryptoError.invalidKey }
        // Locking discards encrypted drafts and uploads, so a wrong password must not end a session that is already open.
        if encryptionUnlocked { try ChatEncryptionSession().unlock(pair, password: password) }
        do { try encryption.unlock(pair, password: password) }
        // A session that was locked anyway keeps the text waiting in it for the next try.
        catch { if encryptionUnlocked { lockEncryption(keepingText: true) } else { encryption.lock() }; throw error }
        encryptionUnlocked = true
        encryptionGeneration += 1
        returnLockedDrafts()
        if selectedChannel?.encrypted == true { loadSelection() }
    }

    func encryptionUnlockScope() throws -> ChatEncryptionUnlockScope {
        guard connected,let owner = currentUserID,let pair = encryptionKeyPair,pair.isInitialized else { throw ChatCryptoError.invalidKey }
        return .init(account:accountGeneration,ownerID:owner,keyGeneration:encryptionGeneration,
                     pairFingerprint:ChatEncryptionWriteRecord.pairFingerprint(pair))
    }
    func unlockEncryption(keyFile:URL,scope:ChatEncryptionUnlockScope,
        read:@Sendable (URL) async throws -> Data = { try await NativeEncryptionKeyFile.read($0) }) async throws {
        guard try encryptionUnlockScope() == scope else { throw CancellationError() }
        let key = try await read(keyFile)
        try Task.checkCancellation()
        guard try encryptionUnlockScope() == scope,let pair = encryptionKeyPair else { throw CancellationError() }
        if encryptionUnlocked { try ChatEncryptionSession().unlock(pair,privateKey:key) }
        do { try encryption.unlock(pair,privateKey:key) }
        catch { if encryptionUnlocked { lockEncryption(keepingText:true) } else { encryption.lock() };throw error }
        encryptionUnlocked = true;encryptionGeneration += 1;returnLockedDrafts()
        if selectedChannel?.encrypted == true { loadSelection() }
    }

    func saveEncryptionKey(chooseDestination: (() async -> URL?)? = nil) async throws -> Bool {
        let scope = try encryptionUnlockScope()
        return try await encryptionKeyExport.save(chooseDestination: chooseDestination, check: { [self] in
            guard encryptionUnlocked, try encryptionUnlockScope() == scope,
                  let pair = encryptionKeyPair, encryption.matchesUnlockedPublicKey(pair.public_key) else { throw CancellationError() }
        }, contents: { [self] in
            guard let pair = encryptionKeyPair else { throw ChatCryptoError.invalidKey }
            return try encryption.keyFileContents(matching: pair)
        })
    }

    /// Text that exists only in memory while encryption is unlocked.
    var hasUnsentEncryptedText: Bool { unsentTexts.contains(where: \.lostOnLock) }
    /// `keepingText` is for every lock that the person did not choose.
    func lockEncryption(reload: Bool = true, keepingText: Bool = false) {
        encryptionKeyExport.cancel()
        cancelPendingSavedFileOpen()
        retireOtherRecordings()
        closeImageViewer();closeDocumentPreview()
        cancelInlineLinkPreviews()
        for task in libraryLinkImageTasks.values { task.cancel() }
        libraryLinkImageTasks.removeAll()
        for task in thumbnailLoads.values { task.cancel() }
        thumbnailLoads.removeAll()
        searchMemory.clear()
        if !keepingText { recoveredThreadEdits.removeAll(where: \.encrypted) }
        else if messageEditorScope?.encrypted != false { recoverUnsavedEdit() }
        // An edit in an ordinary conversation does not depend on the key.
        if messageEditorScope?.encrypted != false { activeMessageEditor = nil; messageEditorScope = nil }
        if selectedChannel?.encrypted != false { loadedHistoryContentScope = nil }
        encryptionGeneration += 1
        encryption.lock(); encryptionUnlocked = false
        for task in encryptedPreviewTasks.values { task.cancel() }
        encryptedPreviewTasks = [:]
        for record in downloadHistory where record.encrypted && record.state.active { cancelDownload(postID:record.postID) }
        if attachmentPicker?.context.encrypted == true { cancelAttachmentPicker() }
        if composerAttachmentContext?.encrypted == true { cancelComposerAttachmentPreparation() }
        if attachmentBatch?.encrypted == true { discardAttachmentBatch() }
        let stoppedUploads = dropUploads(where: \.encrypted)
        if !stoppedUploads.batches.isEmpty {
            showNotice(.init(kind: .upload, text: NativeLocalizedStrings.text("Uploads in encrypted conversations stopped because encryption was locked. Check those conversations before attaching the files again.") + stoppedUploads.removedFilesNote))
        }
        thumbnailCache.removeAllObjects()
        galleryPreviews.removeAllObjects()
        if keepingText { holdLockedDrafts() } else { lockedDrafts = [:] }
        pendingMessages.removeAll(where: \.encrypted)
        for id in encryptedDraftChannels { drafts[id] = nil }
        for id in encryptedDraftThreads { threadDrafts[id] = nil }
        encryptedDraftChannels = []; encryptedDraftThreads = []
        let selectedIsEncrypted = selectedChannel?.encrypted == true
        let threadIsSensitive = threadRoot.map { root in
            channels.first(where: { $0.id == root.channel_id })?.encrypted != false
        } ?? false
        if threadIsSensitive, let root = threadRoot { threadDrafts[root.id] = nil }
        if selectedIsEncrypted || threadIsSensitive { closeThread() }
        if selectedIsEncrypted && reload { loadSelection() }
    }
    private func holdLockedDrafts() {
        for message in pendingMessages.reversed() where message.encrypted {
            keepAsDraft(message)
            if let attempt = message.attempt ?? message.earlier { deliveryChecks.add(attempt, to: message.place) }
        }
        if let root = threadRoot, channelsByID[root.channel_id]?.encrypted != false { encryptedDraftThreads.insert(root.id) }
        func hold(_ text: String?, _ channelID: Int64, _ rootID: Int64?) {
            let place = NativeDeliveryChecks.Place(channelID: channelID, rootID: rootID)
            guard let text, !text.isEmpty else { return }
            lockedDrafts[place] = (NativeUploadQueue.text(text, before: lockedDrafts[place]?.text ?? ""), deliveryChecks.attempts[place] ?? lockedDrafts[place]?.attempt)
        }
        for id in encryptedDraftChannels { hold(drafts[id], id, nil) }
        for id in encryptedDraftThreads { if let channelID = threadDraftChannelIDs[id] { hold(threadDrafts[id], channelID, id) } }
    }
    private func returnLockedDrafts() {
        let returned = lockedDrafts
        lockedDrafts = [:]
        for (place, kept) in returned {
            if let root = place.rootID {
                encryptedDraftThreads.insert(root); threadDraftChannelIDs[root] = place.channelID
                threadDrafts[root] = NativeUploadQueue.text(kept.text, before: threadDrafts[root] ?? "")
            } else {
                encryptedDraftChannels.insert(place.channelID)
                drafts[place.channelID] = NativeUploadQueue.text(kept.text, before: drafts[place.channelID] ?? "")
            }
            if let attempt = kept.attempt { noteUnconfirmedDelivery(attempt, channelID: place.channelID, rootID: place.rootID) }
        }
    }

    func canRead(_ channelID: Int64) -> Bool {
        guard let channel = channels.first(where: { $0.id == channelID }) else { return false }
        return canRead(channel)
    }

    /// The account is unlocked, but the key stored for this conversation belongs to another key pair.
    func hasUnusableKey(_ channel: ChatChannel) -> Bool {
        connected && channel.encrypted && channel.is_joined != false && channel.is_closed != true && !knownClosedChannelIDs.contains(channel.id)
            && encryptionUnlocked && encryptionKeyPair.map { encryption.matchesUnlockedPublicKey($0.public_key) } == true
            && channel.channel_key_enc?.isEmpty == false && (try? encryption.key(for: channel)) == nil
    }
    /// Why messages of this conversation cannot be read. Unlocking helps only when the key itself is locked.
    func unreadableReason(_ channelID: Int64, whenLocked: String) -> String {
        guard let channel = channels.first(where: { $0.id == channelID }) else { return NativeLocalizedStrings.text("This conversation is not available now.") }
        if hasUnusableKey(channel) { return NativeLocalizedStrings.text("This conversation can't be opened with your current encryption key.") }
        return channel.encrypted ? whenLocked : NativeLocalizedStrings.text("This conversation is not available now.")
    }
    func canRemindAboutEncryption(_ user: ChatUser) -> Bool {
        connected && !serverPolicy.encryptionDisabled && user.user_id != currentUserID && user.canStartConversation && encryptionReminders[user.user_id] == nil
            && !ChatEncryptedChannelInvitation.hasUsablePublicKey(user)
    }
    /// Notifies one person. A lost reply is never followed by a second notification.
    func remindAboutEncryption(_ user: ChatUser) async throws {
        guard canRemindAboutEncryption(user), let api = client else { throw ChatAPIError.connection }
        let epoch = accountGeneration
        let people = try await api.users(); try checkConversationSession(epoch)
        guard let fresh = people.first(where: { $0.user_id == user.user_id }), fresh.canStartConversation else { throw ChatTransferError(interfaceKey: "This person is no longer available.") }
        guard canRemindAboutEncryption(fresh) else { throw ChatTransferError(interfaceKey: "This person has already set up encryption. Refresh the list.") }
        encryptionReminders[fresh.user_id] = .unconfirmed
        do { try await api.notifyEncryptionSetup(userIDs: [fresh.user_id]) }
        catch ChatAPIError.server(let code) {
            if epoch == accountGeneration { encryptionReminders[fresh.user_id] = nil }
            throw ChatAPIError.server(code)
        }
        try checkConversationSession(epoch)
        encryptionReminders[fresh.user_id] = .sent
    }
    private func canRead(_ channel: ChatChannel) -> Bool {
        guard !knownClosedChannelIDs.contains(channel.id),
              channel.is_closed != true, channel.is_joined != false else { return false }
        if channel.type == "chatbot", let bot = channel.creator_id, blockedBotIDs.contains(bot) || pendingBotSubscriptions[bot] != nil || botSubscriptionRecoveryError != nil { return false }
        return !channel.encrypted || (try? encryption.key(for: channel)) != nil
    }
    private func canReadMessageActionSource(_ post: ChatPost) -> Bool {
        connected && post.type != "system" && !post.hasDeletedSource(in: deletedPostIDs)
            && canRead(post.channel_id) && channels.first(where: { $0.id == post.channel_id })?.is_joined != false
    }
    func mentionProfileIDs(for post: ChatPost) -> Set<Int64> {
        canReadMessageActionSource(post) ? profileMentionIDs : []
    }

    func canAct(on post: ChatPost) -> Bool {
        canInteract && canReadMessageActionSource(post) && !pendingMessageActions.contains(post.id)
    }
    func canChangeOwnMessage(_ post: ChatPost) -> Bool {
        canAct(on: post) && currentUserID != nil && post.creator_id == currentUserID
    }
    func canOpenReminderSource(_ post:ChatPost) -> Bool {
        guard connected, !isEditingMessage, let origin = post.props?.forward, origin.isReminder,
              (post.delete_at ?? 0) == 0, !deletedPostIDs.contains(post.id),
              !deletedPostIDs.contains(origin.origin_post_id) else { return false }
        if let thread = origin.navigationThreadID, deletedPostIDs.contains(thread) { return false }
        for channelID in [post.channel_id, origin.origin_channel_id] {
            guard canRead(channelID), channels.first(where: { $0.id == channelID })?.is_joined != false else { return false }
        }
        return true
    }
    func openReminderSource(_ post:ChatPost) {
        guard canOpenReminderSource(post),let origin = post.props?.forward else { return }
        navigateToMessage(channelID:origin.origin_channel_id,postID:origin.origin_post_id,threadID:origin.navigationThreadID)
    }
    func wireMessage(_ text: String, channelID: Int64) throws -> String {
        guard let channel = channels.first(where: { $0.id == channelID }) else { throw ChatCryptoError.invalidKey }
        return try encryption.wireMessage(text, channel: channel)
    }
    func systemEventText(_ post: ChatPost, archivedChannel: ChatChannel? = nil, replyAuthorID: Int64? = nil) -> String {
        post.systemEventText(names: names, viewerID: userID, readDeletedContent: { [self] content in
            let channelID = content.channelID ?? post.channel_id
            let source = archivedChannel?.id == channelID ? archivedChannel : channels.first { $0.id == channelID }
            guard content.encrypted || source?.encrypted == true else { return content.isFile ? content.text : ChatMentions.named(content.text, names: mentionNames) }
            guard connected, let source, source.encrypted,
                  archivedChannel?.id == channelID || (source.is_joined != false && canRead(channelID)) else { return nil }
            if content.isFile { return try? encryption.filename(content.text, channel: source) }
            return (try? encryption.message(content.text, channel: source)).map { ChatMentions.named($0, names: mentionNames) }
        }, replyAuthorID: replyAuthorID)
    }

    func messageText(_ post: ChatPost) -> String {
        guard let channel = channels.first(where: { $0.id == post.channel_id }) else { return "Message unavailable" }
        if post.type == "system" { return systemEventText(post) }
        do { return try encryption.message(post.message, channel: channel) }
        catch { return encryptionUnlocked ? "Could not decrypt this message" : "Encrypted message" }
    }
    func copyableMessageText(for post: ChatPost) -> String? {
        guard let channel = selectedChannel, channel.id == post.channel_id, channel.is_joined != false,
              canRead(channel.id), let current = readerPost(for: post),
              !current.hasDeletedSource(in: deletedPostIDs), !current.isDeletedPoll else { return nil }
        if current.isReply {
            guard let root = threadRoot, root.channel_id == channel.id, root.id == current.thread_id,
                  !root.hasDeletedSource(in: deletedPostIDs), !root.isDeletedPoll else { return nil }
        }
        let text = current.type == "system" ? systemEventText(current) : try? encryption.message(current.message, channel: channel)
        return text.flatMap { $0.isEmpty ? nil : $0 }
    }
    func copyMessage(_ post: ChatPost, account: Int, to pasteboard: NSPasteboard = .general) {
        guard account == accountGeneration, let text = copyableMessageText(for: post) else { return }
        _ = NativeDraftPasteboard.write(text, names: mentionNames, to: pasteboard)
    }
    func attachmentName(_ post: ChatPost) -> String {
        guard let name = post.file_props?.name, let channel = channels.first(where: { $0.id == post.channel_id }) else { return "Attachment" }
        return (try? encryption.filename(name, channel: channel)).map(ChatMultipartBody.withoutDirectionControls) ?? "Encrypted attachment"
    }
    /// Nil when the name cannot be read, so a list does not sort by a placeholder.
    func readableAttachmentName(_ post: ChatPost) -> String? {
        guard let name = post.file_props?.name, let channel = channels.first(where: { $0.id == post.channel_id }) else { return nil }
        return try? encryption.filename(name, channel: channel)
    }
    func canReadImageSource(_ post: ChatPost) -> Bool {
        !pollContentWasRemoved(post) && !post.hasDeletedSource(in: deletedPostIDs) && canRead(post.channel_id)
            && channels.first(where: { $0.id == post.channel_id })?.is_joined != false
    }

    /// Restores the saved sign-in, waiting for the server when it cannot be reached yet.
    func restoreSessionWhenReachable(loadAccount: @escaping () async throws -> ChatAccount? = { try await ChatAccountKeychain.loadAsync() }) async -> NativeConnectOutcome {
        // Read the Keychain once, so waiting cannot ask for its permission again and again.
        var saved: ChatAccount?
        return await sessionRestore.run(waiting: { [weak self] waiting in
            guard let self else { return }
            waitingForServer = waiting
            if waiting { waitingReason = error ?? waitingReason; error = nil }
        }, attempt: { [weak self] in
            guard let self else { return .superseded }
            return await restoreSavedSession(loadAccount: {
                if saved == nil { saved = try await loadAccount() }
                return saved
            })
        })
    }

    /// Signing in by hand, or quitting, ends the wait. An attempt in progress loses its authority to connect.
    @discardableResult func stopWaitingForServer() -> Bool {
        guard !connected, sessionRestore.isRunning else { return false }
        sessionRestore.cancel()
        waitingForServer = false
        if connecting { connectionGeneration += 1; connecting = false }
        return true
    }

    /// Waits again after the sign-in window was closed without signing in. The saved sign-in is read again, because it may have been removed there.
    @discardableResult func resumeWaitingForServer(loadAccount: @escaping () async throws -> ChatAccount? = { try await ChatAccountKeychain.loadAsync() }) async -> NativeConnectOutcome {
        // The attempt that was stopped may still be finishing.
        while restoringSavedSession {
            do { try await Task.sleep(nanoseconds: 50_000_000) } catch { return .superseded }
        }
        guard !connected, !connecting else { return connected ? .connected : .superseded }
        return await restoreSessionWhenReachable(loadAccount: loadAccount)
    }

    @discardableResult func restoreSavedSession(loadAccount: (() async throws -> ChatAccount?)? = nil) async -> NativeConnectOutcome {
        guard !connected, !connecting, !restoringSavedSession else { return connected ? .connected : .superseded }
        restoringSavedSession = true
        let expected = connectionGeneration
        defer { restoringSavedSession = false }
        do {
            let saved: ChatAccount?
            if let loadAccount { saved = try await loadAccount() }
            else { saved = try await ChatAccountKeychain.loadAsync() }
            guard !Task.isCancelled, !connected, !connecting, expected == connectionGeneration else { return .superseded }
            guard let saved else { return .noSavedAccount }
            return await openConnection(using: saved)
        } catch {
            guard !Task.isCancelled, !connected, !connecting, expected == connectionGeneration else { return .superseded }
            self.error = "Could not continue your last session. Sign in again."
            return .failed
        }
    }

    @discardableResult func connect(using supplied: ChatAccount? = nil) async -> NativeConnectOutcome {
        stopWaitingForServer()
        return await openConnection(using: supplied)
    }

    /// Loading history clears `error`, so a problem with saving the sign-in is shown as a notice.
    func signIn(using account: ChatAccount, warning: String?) async {
        let outcome = await connect(using: account), expected = connectionGeneration
        if let warning { showNotice(.init(kind: .signIn, text: warning)) }
        // A sign-in in the Keychain is tried again, like at launch. Others would be gone after a restart anyway,
        // and closing the sign-in window continues the wait from the Keychain.
        else if outcome == .unreachable, account.sessionStorage == .keychain {
            Task { [weak self] in
                guard let self, connectionGeneration == expected else { return }
                await restoreSessionWhenReachable { account }
            }
        }
    }

    @discardableResult private func openConnection(using supplied: ChatAccount?) async -> NativeConnectOutcome {
        guard !connecting else { return .superseded }
        rememberTitlesOfUnsentText()
        if !pendingMessages.isEmpty {
            // This connection can no longer say whether the message on its way arrived.
            let dispatched = pendingMessages.first { $0.attempt != nil }
            unsentReplies += pendingMessages.compactMap { message in
                message.notification.map { ($0, message.attempt == nil ? Self.replyKeptNotice : Self.unconfirmedDeliveryNotices[message.rootID == nil ? 0 : 1]) }
            }
            returnPendingMessages()
            if let dispatched, let attempt = dispatched.attempt {
                noteUnconfirmedDelivery(attempt, channelID: dispatched.channelID, rootID: dispatched.rootID)
            }
        }
        interruptSubmittedSlashCommand()
        // Files cannot follow a sign-in. Their text goes back to its composer first.
        let reviewedFilesNote = attachmentBatch.map { $0.hasLeftReview ? removedFilesNote([$0]) : "" } ?? ""
        discardAttachmentBatch()
        let stoppedUploads = dropUploads { _ in true }
        flushRecoverableDrafts(); draftStore?.deactivate()
        emojiRecentSync.attach(nil)
        stickers.attach(nil);avatars.attach(nil);profileRefreshTask?.cancel();profileRefreshTask = nil;channelMemberIDs = [:]
        resetQuickSwitchState()
        pollAttachmentOwner = nil
        resetBotSubscriptionState()
        resetBotActionRecovery()
        resetSlashRecovery()
        scheduleClock = nil
        resetScheduledCreationRecovery()
        resetPollCreationRecovery()
        resetPromotionRecovery()
        resetCalendarCreationRecovery()
        resetCalendarSettings()
        webhookBusy = false
        resetForwardRecovery()
        resetInvitationRecovery()
        resetEncryptedCreationRecovery()
        resetAdministratorStatus()
        guestManagement.deactivate()
        encryptionChanges.deactivate()
        archiveDeletions.deactivate()
        connecting = true
        messageEditPolicy = nil; hidesLinkPreviews = true; allowsReadStatus = false; serverPolicy = .unknown; displaySettingsRevision = UUID()
        recoverUnsavedEdit()
        activeMessageEditor = nil; messageEditorScope = nil
        lockEncryption(reload: false, keepingText: true)
        disconnectLive()
        notifications.suspendAccount()
        connectionGeneration += 1
        pendingMessageActions.removeAll();postHashtagsNeedRefresh = [];pinStateNeedsRefresh = [];collectionWatches = [:];launcherBusy = false;launcherNeedsRefresh = false;regionalSettingsBusy = false;regionalSettingsNeedRefresh = false;regionalDisplay = nil;pairedDevicesBusy = false;pairedDevicesNeedRefresh = false;profileEditingBusy = false;profileEditingNeedsRefresh = false;manualPresenceBusy = false;manualPresenceNeedsRefresh = false;emojiPreferences.activate(scope: nil);nameSettings = nil;nameSettingsBusy = false;nameSettingsNeedRefresh = false;nameReadRevision = UUID();sidebarSettings = nil;sidebarSettingsBusy = false;sidebarSettingsNeedRefresh = false;sidebarAnchor = nil;sidebarReadRevision = UUID();appearanceSettings = nil;appearanceSettingsBusy = false;appearanceSettingsNeedRefresh = false;appearanceReadRevision = UUID();channelAlertsBusy = false;channelAlertsNeedRefresh = [];notificationPreferencesBusy = false;notificationPreferencesNeedRefresh = false;scheduleBusy = false;reminderBusy = false;conversationOrganizationBusy = false;unresolvedOrganization = [];unresolvedMembership = [];unresolvedChannelDetails = [];pendingHistoryArchives = [:];pendingChannelClosures = [:];knownClosedChannelIDs = [];channelActionRecoveryError = nil;channelActionScope = nil;channelActionJournal.deactivate();reminderRevision = UUID()
        let expected = connectionGeneration
        func checkCurrent() throws {
            try Task.checkCancellation()
            guard expected == connectionGeneration else { throw CancellationError() }
        }
        cancelTransfers()
        connected = false
        error = nil
        generation += 1
        historyTask?.cancel()
        closeThread()
        pendingLocation = nil
        selection = nil
        channelPermissions = nil
        currentUserID = nil
        accountDisplay = ""
        directory = []
        channels = []; posts = []; names = [:]; channelNames = [:]; readThroughByChannel = [:]; visits = .init()
        client = nil
        thumbnailCache.removeAllObjects()
        galleryPreviews.removeAllObjects()
        defer { if expected == connectionGeneration { connecting = false } }
        do {
            let saved = try ChatConnectionAccount.select(supplied: supplied, current: account)
            let imported: ChatAccount
            if let quick = saved.connectionAddress {
                guard let identity = saved.serverIdentity else { throw ChatSignInError.response }
                let resolved = try await resolveQuickConnect(quick, identity)
                try checkCurrent()
                imported = ChatAccount(session: .init(baseURL: resolved.baseURL, sid: saved.session.sid, synoToken: saved.session.synoToken, tlsServerName: resolved.tlsServerName),
                    username: saved.username, importedFromOfficialApp: saved.importedFromOfficialApp,
                    connectionAddress: quick, serverIdentity: identity, sessionStorage: saved.sessionStorage)
            } else { imported = saved }
            let api = try makeClient(imported.session)
            api.onExpiredSession = { [weak self, weak api] code in Task { @MainActor [weak self] in self?.sessionEnded(code, api: api) } }
            let reading = Task.detached(priority: .userInitiated) { try await NativeAccountReads.load(api) }
            accountReads = reading
            let reads = try await withTaskCancellationHandler { try await reading.value } onCancel: { reading.cancel() }
            defer { reads.version.cancel() }
            try checkCurrent()
            let (users, myID, accountRefusal) = try await identifyAccount(named: imported.username, among: reads.users, using: api, checkCurrent: checkCurrent)
            let loaded = reads.channels, loadedNameSettings = reads.names
            let loadedFormat = loadedNameSettings?.prefer_user_name_format ?? .nickname
            let loadedNames = Dictionary(users.map { ($0.user_id, loadedFormat.display($0)) }, uniquingKeysWith: { first, _ in first })
            let conversationNames = NativeConversationBootstrap.resolve(channels: loaded, names: loadedNames, currentUserID: myID)
            let loadedChannelNames = conversationNames.titles
            let loadedMemberIDs = conversationNames.memberIDs
            try checkCurrent()
            // Publish one coherent account snapshot only after all bootstrap reads finish.
            let verifiedDraftIdentity = ChatNotificationAccountScope.make(account: imported, userID: myID)
            if verifiedDraftIdentity == nil || draftIdentity != verifiedDraftIdentity {
                deliveryChecks = .init(); slashReplies = []; lockedDrafts = [:]; recoveredThreadEdits = []; checkedDraftThreads = []; encryptionReminders = [:]; titlesOfUnsentText = [:]; longMessageSnippetDrafts = [:]
                drafts = [:];pollDrafts = [:];pollAttachments = [:];pollAttachmentOwner = nil;snippetDrafts = [:];scheduleDrafts = [:];independentScheduleDrafts = [:];scheduledEditAttempts = [:]; threadDrafts = [:];threadDraftChannelIDs = [:];deletedPostIDs = []
            }
            draftIdentity = verifiedDraftIdentity
            account = imported
            accountDisplay = imported.username + " · " + (imported.session.baseURL.host ?? "Synology Chat")
            directory = users; names = loadedNames; channelNames = loadedChannelNames;channelMemberIDs = loadedMemberIDs
            currentUserID = myID; channelPermissions = reads.permissions
            regionalDisplay = reads.regional
            sidebarSettings = reads.sidebar
            appearanceSettings = reads.appearance
            nameSettings = loadedNameSettings
            hidesLinkPreviews = reads.display?.hidesPreviews ?? true
            messageEditPolicy = reads.display?.editPolicy
            allowsReadStatus = reads.display?.allow_read_status == true
            serverPolicy = reads.display?.policy ?? .unknown
            let notificationScope = verifiedDraftIdentity
            emojiPreferences.activate(scope: notificationScope)
            if notificationScope != nil { emojiRecentSync.attach(api) }
            notificationRouting.activate(scope: notificationScope)
            notifications.activateAccount(scope: notificationScope)
            restoreBotSubscriptions(scope: notificationScope)
            restoreBotActionRecovery(scope: notificationScope)
            restoreSlashRecovery(scope: notificationScope)
            restoreWebhookRecovery(scope:notificationScope)
            restoreScheduledCreationRecovery(scope:notificationScope)
            restorePollCreationRecovery(scope:notificationScope)
            restorePromotionRecovery(scope:notificationScope)
            restoreCalendarCreationRecovery(scope:notificationScope)
            restoreForwardRecovery(scope:notificationScope)
            restoreInvitationRecovery(scope:notificationScope)
            restoreEncryptedCreationRecovery(scope:notificationScope)
            restoreConversationStarts(scope: notificationScope)
            restoreEncryptedConversationRecovery(scope:notificationScope)
            guestManagement.activate(scope: notificationScope)
            encryptionChanges.activate(scope: notificationScope, ownerID: myID)
            archiveDeletions.activate(scope: notificationScope, ownerID: myID)
            client = api
            if let notificationScope { restoreChannelActions(scope:notificationScope,loaded:loaded) }
            else { channelActionRecoveryError = NativeLocalizedStrings.text("Could not identify this account for safe channel-action recovery. Archiving and closing are disabled.") }
            stickers.attach(api);avatars.attach(api)
            channels = loaded.sorted { title($0).localizedCaseInsensitiveCompare(title($1)) == .orderedAscending }
            restoreRecoverableDrafts(scope: notificationScope)
            connected = true
            watchRoute()
            if let accountRefusal { showNotice(.init(kind: .access, text: accountRefusal)) }
            for reply in unsentReplies where reply.destination.accountScope == notificationScope {
                reportUnsentReply(reply.destination, reason: reply.reason, opening: false)
            }
            unsentReplies.removeAll { $0.destination.accountScope == notificationScope }
            for reply in notificationReplies { keepReplyVisible(reply.id) }
            if !stoppedUploads.batches.isEmpty || !reviewedFilesNote.isEmpty {
                let note = stoppedUploads.removedFilesNote.isEmpty ? reviewedFilesNote : stoppedUploads.removedFilesNote
                showNotice(.init(kind: .upload, text: NativeLocalizedStrings.text("Uploads stopped when you signed in again. Check the conversations before attaching those files again.") + note))
            }
            openLastConversation()
            // Reads needed one by one must not keep the conversation list waiting.
            signInMemberReads = [:]
            let open = selection
            signInMemberTask = readMembersInBackground(conversationNames.unresolved.filter { $0 == open } + conversationNames.unresolved.filter { $0 != open }, api: api, session: expected)
            if restoreNotificationPreference, !notificationsEnabled, notificationDefaults?.bool(forKey: "nativePreviewNotificationsEnabled") == true {
                await toggleNotifications(restoreOnly: true)
                try checkCurrent()
            }
            if restoreNotificationPreference, !notificationsEnabled, let notificationDefaults, notificationDefaults.object(forKey: "nativePreviewNotificationsEnabled") == nil || notifications.neverAsked {
                showNotice(.init(kind: .notifications, text: NativeLocalizedStrings.text("Notifications are off. Turn them on to hear about new messages while you use other apps.")))
            }
            do {
                let version = try await reads.version.value
                try checkCurrent()
                // The address can have changed since this sign-in began.
                startLiveConnection(session: self.account?.session ?? imported.session, version: version, expected: expected)
            } catch is CancellationError { throw CancellationError() }
            catch {
                try checkCurrent()
                liveStatus = .offline
                openLastConversation(whileNotificationWaits: true)
                self.error = Self.liveStartFailure
                retryLiveStart(expected: expected)
            }
            return .connected
        } catch is CancellationError {
            if expected == connectionGeneration { signOutLocally() }
            return .superseded
        } catch {
            guard expected == connectionGeneration, !Task.isCancelled else { return .superseded }
            self.error = (error as? LocalizedError)?.errorDescription ?? NativeLocalizedStrings.text("Could not load conversations.")
            if (error as? ChatAPIError)?.isExpiredSession == true { refusedAccount = supplied ?? account }
            return .failure(error)
        }
    }

    /// The last sign-in that the server refused. It is not offered again.
    private(set) var refusedAccount: ChatAccount?
    /// A request can learn this before the live connection does.
    private func sessionEnded(_ code: Int, api: ChatAPIClient?) {
        guard connected, !signingOut, let api, client === api, let account, refusedAccount?.session.sid != account.session.sid else { return }
        refusedAccount = account
        showNotice(.init(kind: .connection, text: ChatAPIError.server(code).message(), offersSignIn: true))
    }

    /// Finds the server that a QuickConnect name stands for.
    var resolveQuickConnect: (_ name: String, _ identity: String) async throws -> ChatResolvedServer = {
        try await ChatServerResolver().resolveServer($0, expectedIdentity: $1)
    }
    private var routeCheck: (id: UUID, task: Task<Void, Never>)?
    private var stopWatchingNetwork: (() -> Void)?

    /// The address found for a QuickConnect name can belong to one network only, so it is looked up again when it
    /// stops answering. The account, open readers, uploads and drafts stay as they are.
    @discardableResult private func checkRoute(networkChanged: Bool = false) -> Task<Void, Never>? {
        guard connected, let api = client, let account, let name = account.connectionAddress, let identity = account.serverIdentity else { return nil }
        if let routeCheck {
            guard networkChanged else { return routeCheck.task }
            routeCheck.task.cancel()
        }
        let expected = connectionGeneration, id = UUID(), resolve = resolveQuickConnect, address = account.session.baseURL
        let task = Task { [weak self] in
            defer { if let self, self.routeCheck?.id == id { self.routeCheck = nil } }
            // Joining a network is reported in several steps.
            if networkChanged { do { try await Task.sleep(nanoseconds: 500_000_000) } catch { return } }
            var found: ChatResolvedServer?
            if await !ChatServerResolver.stillAnswers(address, expected: identity, network: api.network) {
                guard !Task.isCancelled else { return }
                found = try? await resolve(name, identity)
            }
            guard let self, !Task.isCancelled, self.connectionGeneration == expected, self.connected, self.client === api, let current = self.account else { return }
            guard let found, found.baseURL != address || found.tlsServerName != current.session.tlsServerName else {
                // The address is right, so there is no need to wait for the next attempt.
                if networkChanged, self.liveStatus == .reconnecting { self.live?.start() }
                return
            }
            let session = ChatSession(baseURL: found.baseURL, sid: current.session.sid, synoToken: current.session.synoToken, tlsServerName: found.tlsServerName)
            self.account = ChatAccount(session: session, username: current.username, importedFromOfficialApp: current.importedFromOfficialApp,
                                       connectionAddress: name, serverIdentity: identity, sessionStorage: current.sessionStorage)
            self.accountDisplay = current.username + " · " + (session.baseURL.host ?? "Synology Chat")
            api.move(to: session)
            self.live?.move(to: session)
        }
        routeCheck = (id, task)
        return task
    }
    private func watchRoute() {
        guard account?.connectionAddress != nil, stopWatchingNetwork == nil else { return }
        stopWatchingNetwork = sessionRestore.watchNetwork { [weak self] in self?.checkRoute(networkChanged: true) }
    }

    /// Restart the transport within the current account. Full sign-in bootstrap
    /// retires readers and must only run when there is no connected account.
    func reconnect() async {
        guard !connecting, !sending else { return }
        guard connected, let api = client, let account else {
            await connect()
            return
        }
        clearError(); explainedBusyCode = nil
        if liveStatus == .rejected {
            // A refused connection would offer the same client version again.
            live?.stop(); live = nil
        }
        if let live {
            live.start()
            checkRoute()
            return
        }
        // Bootstrap can load conversations even when the runtime manifest fails.
        // Retry that read without replacing the account or its open readers.
        let expected = connectionGeneration
        connecting = true
        defer { if expected == connectionGeneration { connecting = false } }
        do {
            await checkRoute()?.value
            let version = try await api.runtimeVersion()
            try Task.checkCancellation()
            guard expected == connectionGeneration, connected else { return }
            startLiveConnection(session: self.account?.session ?? account.session, version: version, expected: expected)
        } catch {
            guard expected == connectionGeneration, !Task.isCancelled else { return }
            liveStatus = .offline
            self.error = Self.liveStartFailure
            retryLiveStart(expected: expected)
        }
    }

    private static let liveStartFailure = "Conversations loaded, but live updates could not connect. Reconnect to try again."
    static var liveStartRetryDelay: UInt64 = 5_000_000_000
    static var busyServerRetryDelay: UInt64 = 30_000_000_000
    /// Once it has started, the live connection repairs itself. Until then nothing else would try again.
    private func retryLiveStart(expected: Int, after first: UInt64? = nil) {
        liveStartRetry?.cancel()
        liveStartRetry = Task { [weak self] in
            var wait = first ?? Self.liveStartRetryDelay
            while true {
                do { try await Task.sleep(nanoseconds: wait) } catch { return }
                guard let self, self.connectionGeneration == expected, self.connected, self.live == nil, self.liveStatus == .offline,
                      let api = self.client else { return }
                if !self.connecting { await self.checkRoute()?.value }
                if !self.connecting, let version = try? await api.runtimeVersion() {
                    guard !Task.isCancelled, self.connectionGeneration == expected, self.connected, self.live == nil, !self.connecting,
                          let session = self.account?.session else { return }
                    if self.error == Self.liveStartFailure { self.error = nil }
                    self.startLiveConnection(session: session, version: version, expected: expected)
                    return
                }
                wait = min(wait * 2, 120_000_000_000)
            }
        }
    }

    private func startLiveConnection(session: ChatSession, version: String, expected: Int) {
        let connection = makeLiveConnection(session, version)
        live = connection
        connection.setUserActive(windowIsActive)
        connection.onStatus = { [weak self] status in
            guard let self, self.connectionGeneration == expected else { return }
            if status != self.liveStatus {
                switch status {
                case .live: ChatLog.note("Live updates connected")
                case .reconnecting: ChatLog.note("Live updates reconnecting")
                case .rejected: ChatLog.note("Live updates refused by the server")
                case .connecting, .offline: break
                }
            }
            self.liveStatus = status
            if status == .live { self.explainedBusyCode = nil; self.dismissNotices(.connection) }
            // The clicked message waits for live updates. The window need not stay empty meanwhile.
            else if status != .connecting, self.connected, self.notificationRouting.pending != nil { self.openLastConversation(whileNotificationWaits: true) }
        }
        connection.onRejected = { [weak self, weak connection] code in
            guard let self, let connection, self.connectionGeneration == expected, self.live === connection else { return }
            self.liveConnectionRefused(code, version: version)
        }
        connection.onRouteDoubt = { [weak self] in
            guard let self, self.connectionGeneration == expected else { return }
            self.checkRoute()
        }
        connection.onReady = { [weak self] in
            guard let self, self.connectionGeneration == expected else { return }
            self.refusedAccount = nil
            self.resyncAfterConnection()
        }
        connection.onEvent = { [weak self] event in
            guard let self, self.connectionGeneration == expected else { return }
            self.handleLiveEvent(event)
        }
        connection.start()
    }

    private func cancelTransfers() {
        retireOtherRecordings()
        cancelAttachmentPicker()
        cancelPendingSavedFileOpen()
        closeDocumentPreview()
        cancelComposerAttachmentPreparation()
        discardAttachmentBatch(); _ = dropUploads { _ in true }
        uploadProgress = nil
        for transfer in downloadTasks.values { transfer.task.cancel() }
        for panel in downloadPanels.values { panel.cancel(nil) }
        downloadPanels = [:]; activeDownloads = [:]; publishDownloadProgress(); downloadHistory = []; downloadSources = [:]; checkingDownloadFiles = false
        downloadTasks = [:]; downloading = []
        sending = false; uploading = false; channelManagementBusy = false
    }

    /// The viewport ticket prevents old layout callbacks from selecting an anchor
    /// in a replacement reader, even when account and channel are unchanged.
    func noteTimelineViewport(postID:Int64, atBottom:Bool, token:UUID, account:Int, channelID:Int64?) {
        guard token == historyViewportToken, account == accountGeneration, channelID == selection,
              posts.contains(where:{ $0.id == postID && $0.channel_id == channelID }) else { return }
        timelineViewport = (postID,atBottom)
        if pageEndsEarly || !atBottom { timelineRecoveryAnchor = postID }
        if placingUnread { placingUnread = false }
    }

    /// Thread callbacks have their own scope: a main-history refresh must not
    /// invalidate a reader that is still looking at the same thread.
    func noteThreadViewport(postID:Int64,atBottom:Bool,token:UUID,account:Int,channelID:Int64?,rootID:Int64?) {
        guard token == nativeThreadViewportToken,account == accountGeneration,channelID == selection,
              let root = threadRoot,root.id == rootID,root.channel_id == channelID,
              replies.contains(where:{ $0.id == postID && $0.thread_id == root.id && $0.channel_id == channelID }) else { return }
        threadViewport = (postID,atBottom)
        if threadViewingContext || !atBottom { threadRecoveryAnchor = postID }
    }

    /// The server refuses a page around a message that is gone. The page is then read around the nearest message that is
    /// still there, and the ones found missing are treated as deleted.
    private func readingPage<Page>(around anchor: Int64, among rows: [ChatPost], while isCurrent: () -> Bool,
                                   read: (Int64) async throws -> Page) async throws -> (page: Page, anchor: Int64) {
        var anchor = anchor, missing: [Int64] = [], step = 1
        while true {
            do {
                let page = try await read(anchor)
                guard isCurrent() else { throw CancellationError() }
                for id in missing {
                    guard let row = rows.first(where: { $0.id == id }) else { continue }
                    applyPostDeletion(postID: id, channelID: row.channel_id, rootID: row.isReply ? row.thread_id : nil)
                }
                return (page, anchor)
            } catch where ChatAPIError.meansMissingPost(error) {
                missing.append(anchor)
                let rest = rows.map(\.id).filter { !missing.contains($0) }
                let later = rest.filter { $0 > anchor }, near = later.isEmpty ? rest.reversed() : later
                guard isCurrent(), missing.count < 8, !near.isEmpty else { throw error }
                // Several in a row can be gone, so the steps grow.
                anchor = near[min(step, near.count) - 1]
                step *= 2
            }
        }
    }

    /// A page is complete between its first and last message, so a loaded one it lacks there is gone as well.
    private func removeRows(_ rows: [ChatPost], missingFrom page: [ChatPost]) {
        let ids = Set(page.map(\.id))
        guard let first = ids.min(), let last = ids.max() else { return }
        for row in rows where (first...last).contains(row.id) && !ids.contains(row.id) {
            applyPostDeletion(postID: row.id, channelID: row.channel_id, rootID: row.isReply ? row.thread_id : nil)
        }
    }

    private func historyReadIsCurrent(_ expected:Int, epoch:Int, encryptionEpoch:Int, channel:ChatChannel) -> Bool {
        // Locking or unlocking changes nothing about an ordinary conversation.
        generation == expected && connectionGeneration == epoch && (!channel.encrypted || encryptionGeneration == encryptionEpoch)
            && selection == channel.id && canRead(channel.id)
            && channels.contains(where:{ $0.id == channel.id && $0.encrypted == channel.encrypted && $0.channel_key_enc == channel.channel_key_enc })
    }

    var canRefreshMessages:Bool { connected && selection != nil && !connecting && !loadingHistory }
    var canRetryMessageContext: Bool {
        guard let request = currentContextRequest, request.status == .pending, !messageContextUnavailable else { return false }
        // Following the link again would replace a thread opened since.
        return canRefreshMessages && !isEditingMessage && threadRoot == nil && imageViewerPost == nil
            && !documentPreviewIsPresented && canRead(request.location.channel)
    }
    func retryMessageContext(reader: UUID) {
        guard reader == historyViewportToken, canRetryMessageContext else { return }
        loadSelection(preservingThread: true, preservingViewport: true, retryingMessageContext: true)
    }
    func refreshMessages() {
        guard canRefreshMessages else { return }
        loadSelection(preservingThread:true,preservingViewport:true)
    }

    private func returnToLatestAfterSend(from reader: UUID) {
        guard historyViewportToken == reader, !isEditingMessage,
              pendingLocation == nil, !notificationOpensNext,
              imageViewerPost == nil, !documentPreviewIsPresented else { return }
        showLatestMessages()
    }

    /// An ordinary page already holds the latest message, so only the reader moves. A first
    /// load still in progress could open at older messages, so it starts again.
    func showLatestMessages() {
        guard !isEditingMessage else { return }
        if pageEndsEarly || refreshFailed || loadedHistoryContentScope == nil { loadSelection(preservingThread: true, returningToLatest: true) }
        else { discardPendingNavigation(keepingHeld: true); latestHistoryScrollRevision = UUID() }
    }

    /// The reader's own reply is shown wherever they were in the thread.
    private func returnToLatestAfterReply(in rootID: Int64) {
        guard threadRoot?.id == rootID, !isEditingMessage, pendingLocation == nil, !notificationOpensNext,
              imageViewerPost == nil, !documentPreviewIsPresented else { return }
        guard threadViewingContext else { ownReplyArrivals.send(rootID); return }
        let reader = nativeThreadViewportToken
        guard !loadingThread else { replyAwaitsLatestPage = rootID; return }
        Task { await returnToLatestThreadReplies(reader: reader) }
    }

    private func retireMainHistoryWindow() {
        contextRequest = nil
        historyViewportToken = UUID()
        timelineViewport = nil
        timelineRecoveryAnchor = nil
        loadedHistoryContentScope = nil
        scrollPostID = nil
        viewingMessageContext = false
        openedAtUnread = false
        placingUnread = false
        refreshFailed = false
        missesLaterMessages = false; refreshBoundary = nil; automaticPagingPaused = false
        canLoadOlder = false
        canLoadNewer = false
    }

    private func discardMainHistoryWindow() {
        generation += 1
        historyTask?.cancel()
        loadingHistory = false
        retireMainHistoryWindow()
        posts = []
        recoverUnsavedEdit()
        activeMessageEditor = nil
        messageEditorScope = nil
        closeThread()
    }

    /// The latest page of a conversation opened earlier. It is shown at once when the conversation is opened again,
    /// and the server's current page then replaces it. Encrypted conversations are never kept.
    private struct RecentPage { let posts: [ChatPost], hasOlder: Bool, account: Int, used: Date }
    private var recentPages: [Int64: RecentPage] = [:]
    private var preparingPages: Set<Int64> = []
    private static let recentPageLimit = 20
    func keepsRecentPage(_ channelID: Int64) -> Bool { recentPages[channelID] != nil }
    /// Many of its messages were removed at once. A page still being read may show them too.
    private func forgetRecentPage(_ channelID: Int64) { recentPages[channelID] = nil; preparingPages.remove(channelID) }

    private func keepRecentPage(_ posts: [ChatPost], of channelID: Int64, hasOlder: Bool) {
        // One server page, so that the first refresh covers every message in it.
        let page = Array(posts.suffix(30))
        recentPages[channelID] = .init(posts: page, hasOlder: hasOlder || page.count < posts.count, account: accountGeneration, used: Date())
        if recentPages.count > Self.recentPageLimit, let oldest = recentPages.min(by: { $0.value.used < $1.value.used })?.key { recentPages[oldest] = nil }
    }

    private func keepLeftConversation() {
        guard let scope = loadedHistoryContentScope, scope.channel != selection, scope.account == accountGeneration, !scope.encrypted,
              !posts.isEmpty, posts.allSatisfy({ $0.channel_id == scope.channel }),
              !pageEndsEarly, !canLoadNewer, !refreshFailed else { return }
        keepRecentPage(posts, of: scope.channel, hasOlder: canLoadOlder)
    }

    /// Puts the kept page on screen. An unread conversation opens at its first unread message instead.
    private func showRecentPage() -> Bool {
        guard let channel = selectedChannel, client != nil, pendingLocation == nil, !isEditingMessage, !channel.encrypted, canRead(channel.id),
              loadedHistoryContentScope != historyContentScope(channel), channel.unread == 0,
              let page = recentPages[channel.id], page.account == accountGeneration else { return false }
        let known = page.posts.filter { !deletedPostIDs.contains($0.id) }
        guard !known.isEmpty else { return false }
        retireMainHistoryWindow()
        posts = known
        canLoadOlder = page.hasOlder
        loadedHistoryContentScope = historyContentScope(channel)
        return true
    }

    /// Reads the latest page before a click, when the pointer rests on a conversation.
    func prepareConversation(_ channelID: Int64) async {
        guard connected, let api = client, channelID != selection, recentPages[channelID] == nil, preparingPages.insert(channelID).inserted else { return }
        defer { preparingPages.remove(channelID) }
        let account = accountGeneration, epoch = connectionGeneration
        guard let channel = channels.first(where: { $0.id == channelID }), !channel.encrypted, channel.unread == 0, canRead(channelID),
              let page = try? await api.posts(channelID: channelID), let known = try? ChatHistoryWindow.validated(page, channelID: channelID),
              !known.isEmpty, preparingPages.contains(channelID), account == accountGeneration, epoch == connectionGeneration, recentPages[channelID] == nil, selection != channelID,
              channels.contains(where: { $0.id == channelID && !$0.encrypted }) else { return }
        keepRecentPage(known, of: channelID, hasOlder: known.count >= 30)
    }

    /// Where an unread conversation opens, or nil to open at the latest message.
    private func unreadWindow(_ channel: ChatChannel, using api: ChatAPIClient, afterGap: Bool = false) async throws -> (viewedAt: Double, page: ChatUnreadWindow)? {
        // Straight after an absence the count is still the old one, so only the time is used.
        guard channel.unread > 0 || afterGap, let reported = channel.last_view_at,
              let viewedAt = [reported, readThroughByChannel[channel.id], newMessagesDivider.readThrough].compactMap({ $0 }).max(),
              viewedAt.isFinite, viewedAt >= 1, viewedAt < Double(Int64.max) else { return nil }
        do {
            let posts = try await api.posts(channelID: channel.id, aroundViewTime: Int64(viewedAt))
            return ChatUnreadWindow(posts: posts, viewedAt: viewedAt, userID: currentUserID,
                                    unread: viewedAt == reported && !afterGap ? channel.unread : nil).map { (viewedAt, $0) }
        } catch {
            // The latest page is still worth showing when only this read fails.
            try Task.checkCancellation()
            return nil
        }
    }

    /// After a long absence, whether the latest page shows only messages the reader has already viewed somewhere.
    private func hasViewed(_ latest: [ChatPost], in channel: ChatChannel) -> Bool {
        guard let viewed = [channel.last_view_at, readThroughByChannel[channel.id], newMessagesDivider.readThrough].compactMap({ $0 }).max(),
              let last = latest.map(\.create_at).max() else { return false }
        return last <= viewed
    }

    func loadSelection(preservingThread: Bool = false, preservingViewport:Bool = false,returningToLatest:Bool = false,
                       retryingMessageContext: Bool = false, resumingAtUnread: Bool = false) {
        if returningToLatest && isEditingMessage {
            error = NativeLocalizedStrings.text("Finish editing the current message before opening a conversation.")
            messageEditErrorSession = messageEditorScope?.id
            return
        }
        if returningToLatest { discardPendingNavigation(keepingHeld: true) }
        keepLeftConversation()
        let showsRecentPage = !preservingViewport && !returningToLatest && !retryingMessageContext && !resumingAtUnread && showRecentPage()
        let preservingViewport = preservingViewport || showsRecentPage
        // Refresh and reconnect retry the interrupted link. A new navigation or
        // an explicit return to latest supersedes it.
        let retryLocation = preservingViewport && !returningToLatest && pendingLocation == nil && !isEditingMessage
            && imageViewerPost == nil && !documentPreviewIsPresented
            && currentContextRequest?.status == .pending && !messageContextUnavailable
        if retryLocation { pendingLocation = currentContextRequest?.location }
        // Only history actually loaded under this reader/account/key may be
        // refreshed in place. A matching channel ID alone is not ownership.
        let keepLoadedPage = (preservingViewport || returningToLatest || resumingAtUnread) && (pendingLocation == nil || retryLocation)
            && (!timelinePosts(inThread: false).isEmpty || viewingMessageContext)
            && selectedChannel.map { channel in
                canRead(channel.id) && loadedHistoryContentScope == historyContentScope(channel)
                    && posts.allSatisfy { $0.channel_id == channel.id }
            } == true
        let retainMain = keepLoadedPage && !returningToLatest && !retryLocation && !resumingAtUnread
        // A scoped Retry needs only the missing post once its context page has
        // loaded. Refresh and reconnect still revalidate the server's window.
        let retainedContextPosts = retryingMessageContext && retryLocation && keepLoadedPage ? posts : nil
        let replacingLoadedPage = keepLoadedPage && (returningToLatest || resumingAtUnread)
        // A source link inside the open thread still verifies both the parent and
        // the reply window. Keep the existing sheet presented during those reads.
        let continuingThread = !retryLocation && client != nil && threadRoot.map { root in
            pendingLocation?.thread == root.id && pendingLocation?.channel == root.channel_id
                && root.channel_id == selection && selectedChannel?.is_joined != false && canRead(root.channel_id)
        } == true
        let retainedThread = preservingThread && pendingLocation == nil
            && threadRoot.map { $0.channel_id == selection && canRead($0.channel_id) } == true ? threadRoot : nil
        let retainedViewer = preservingViewport && pendingLocation == nil && !returningToLatest
            && (threadRoot == nil || retainedThread != nil) && selectedChannel.map { canRead($0.id) } == true
            ? openAttachmentViewer : nil
        let retainEditor = messageEditorScope.map { scope in
            guard let channel = selectedChannel,scope.account == accountGeneration,scope.encryption == encryptionGeneration,
                  scope.channel == channel.id,scope.encrypted == channel.encrypted,scope.key == channel.channel_key_enc,canRead(channel.id) else { return false }
            return (retainMain && timelinePosts(inThread: false).contains { $0.id == scope.post })
                || (retainedThread?.channel_id == channel.id && (retainedThread?.id == scope.post
                    || timelinePosts(inThread: true).contains { $0.id == scope.post && $0.channel_id == channel.id && $0.thread_id == retainedThread?.id }))
        } == true
        let retainedAnchor:Int64? = retainMain && (pageEndsEarly || timelineViewport?.atBottom == false)
            ? timelineViewport?.postID ?? (pageEndsEarly ? timelineRecoveryAnchor ?? scrollPostID : nil) : nil
        let retainedContext = pageEndsEarly,readerAtEnd = timelineViewport?.atBottom == true,retainedOlder = canLoadOlder,cachedLatest = refreshBoundary ?? posts.last?.id
        // A page that ends early takes no arrivals, so it cannot hide a gap.
        if retainMain && !retainedContext { refreshBoundary = cachedLatest }
        if !keepLoadedPage { retireMainHistoryWindow() }
        if retainedViewer == nil { closeImageViewer() }
        if continuingThread {
            retireOtherRecordings()
            closeDocumentPreview()
        }
        if !retainEditor {
            if let parked = parkedMessageEdit { recoverMessageEdit(owner: parked.owner, text: parked.text) }
            recoverUnsavedEdit()
            activeMessageEditor = nil;messageEditorScope = nil
        }
        canonicalReadKeys.removeAll()
        historyReadUpdates.removeAll()
        visibleChannelID = nil; visibleThreadTarget = nil
        let retainedThreadGeneration = threadGeneration
        // Retire a previous transport's loading ownership without discarding
        // the same thread's rows, pagination or viewport ticket.
        if retainedThread != nil || continuingThread {
            threadReadRevision = UUID()
            threadRefreshRequestID = nil
            loadingThread = continuingThread
        }
        let navigationThreadRevision = threadReadRevision
        generation += 1
        let expected = generation
        historyTask?.cancel()
        if !keepLoadedPage { posts = [] }
        if retainedThread == nil && !continuingThread { closeThread(preservingAttachmentViewer: retainedViewer != nil) }
        clearError()
        loadingHistory = false
        guard let channel = selectedChannel, let api = client else { return }
        guard canRead(channel.id) else {
            // Otherwise the panel below explains why, and unlocking would not help.
            if channel.encrypted, hasEncryptionKeyPair, !encryptionUnlocked { error = "Unlock this encrypted conversation to read its messages." }
            return
        }
        loadingHistory = true
        let explicitLocation = pendingLocation?.channel == channel.id ? pendingLocation : nil
        let location = explicitLocation
        if let location { contextRequest = (historyViewportToken, location, .pending) }
        if !keepLoadedPage { viewingMessageContext = location != nil;timelineRecoveryAnchor = location?.post }
        pendingLocation = nil
        let historyKey = beginHistoryRead()
        let epoch = connectionGeneration, encryptionEpoch = encryptionGeneration, latestRevision = latestHistoryScrollRevision
        historyTask = Task {
            var historyInstalled = false
            defer {
                historyReadUpdates[historyKey] = nil
                if generation == expected {
                    loadingHistory = false
                    if continuingThread, threadReadRevision == navigationThreadRevision { loadingThread = false }
                }
            }
            do {
                if retainMain {
                    let windows: [ChatMainHistoryRefreshWindow], gapStart: Int64?
                    do {
                        func refresh(_ anchor: Int64?) async throws -> [ChatMainHistoryRefreshWindow] {
                            try await api.mainHistoryRefresh(channelID:channel.id,anchorID:anchor,
                                                             context:retainedContext,cachedLatest:cachedLatest,
                                                             onScreen:{ anchor == nil ? self.timelineViewport?.postID : nil })
                        }
                        if let retainedAnchor {
                            do {
                                windows = try await readingPage(around: retainedAnchor, among: posts, while: {
                                    historyReadIsCurrent(expected,epoch:epoch,encryptionEpoch:encryptionEpoch,channel:channel)
                                }, read: refresh).page
                            } catch where ChatAPIError.meansMissingPost(error) && !retainedContext {
                                // Nothing near the reader's place is left, so the newest messages have to do.
                                windows = try await refresh(nil)
                            }
                        } else { windows = try await refresh(nil) }
                        gapStart = nil
                    } catch let gap as ChatMainHistoryGap {
                        windows = gap.windows
                        gapStart = (windows.compactMap { $0.posts.last?.id } + [cachedLatest ?? 0]).max()
                    }
                    try Task.checkCancellation()
                    guard historyReadIsCurrent(expected,epoch:epoch,encryptionEpoch:encryptionEpoch,channel:channel) else { return }
                    let retainedIDs = Set(posts.map(\.id).filter { $0 <= gapStart ?? .max })
                    var merged = posts
                    for window in windows {
                        if window.complete { merged.removeAll() }
                        else if let lower = window.posts.first?.id,let upper = window.posts.last?.id {
                            merged.removeAll { $0.id >= lower && (window.latest || $0.id <= upper) }
                        } else if window.latest { merged.removeAll() }
                        merged = ChatTimeline.merge(merged,window.posts,excluding:deletedPostIDs)
                    }
                    // A bounded refresh can omit the requested message itself. Verify
                    // that source before interpreting its disappearance as a deletion.
                    // An open thread has its own exact root read below.
                    if let request = currentContextRequest, request.status == .available {
                        let sourceID = request.location.thread ?? request.location.post
                        if sourceID != retainedThread?.id, !deletedPostIDs.contains(sourceID),
                           (retainedAnchor == sourceID || !merged.contains(where: { $0.id == sourceID })),
                           !windows.contains(where: { $0.posts.contains(where: { $0.id == sourceID }) }) {
                            let exact = try await api.context(channelID: channel.id, postID: sourceID,
                                                              requiresRoot: request.location.thread != nil, retaining: [])
                            guard historyReadIsCurrent(expected,epoch:epoch,encryptionEpoch:encryptionEpoch,channel:channel) else { return }
                            merged.removeAll { $0.id == sourceID }
                            merged.append(contentsOf: exact.posts)
                            let hasSource = !exact.posts.isEmpty || historyReadUpdates[historyKey]?[sourceID] != nil
                            let status: ContextStatus = hasSource ? .available : (exact.lookupFailed ? .pending : .unavailable)
                            contextRequest = (historyViewportToken, request.location, status)
                        }
                    }
                    // Messages that arrived during the refresh belong after the ones still missing.
                    if let gapStart { merged.removeAll { $0.id > gapStart } }
                    // Older rows were not checked by this refresh. At the end of the conversation nobody looks at them,
                    // so they are read again when somebody scrolls up. Work that is open on one of them keeps them.
                    let dropsUnchecked = showsRecentPage || (retainedAnchor == nil && !retainedContext && gapStart == nil && readerAtEnd
                        && timelineViewport?.atBottom == true && !isEditingMessage && retainedViewer == nil && currentContextRequest == nil)
                    let mergedCount = merged.count
                    if dropsUnchecked, let checked = windows.filter(\.latest).compactMap({ $0.posts.first?.id }).min() {
                        // What is on screen or still sounding stays, with everything after it.
                        let first = min(checked, timelineViewport?.postID ?? checked, playingInlineAudioPostIDs.intersection(merged.map(\.id)).min() ?? checked)
                        merged.removeAll { $0.id < first }
                    }
                    let dropped = merged.count < mergedCount
                    let previousLast = posts.last?.id
                    let refreshed = reconcileHistory(merged,key:historyKey,includeNew:!retainedContext && gapStart == nil,includeReplyUpdates:false,retainingUpdateIDs:dropped ? Set(merged.map(\.id)) : retainedIDs)
                    keepEditorOfMissingMessage(among: refreshed, inThread: false) { id in windows.contains { window in
                        window.complete || window.latest && id >= window.posts.first?.id ?? 0
                            || window.posts.first.map { $0.id <= id } == true && window.posts.last.map { $0.id >= id } == true
                    } }
                    posts = refreshed
                    if let last = posts.last?.id, last != previousLast { placingUnread = true }
                    canLoadOlder = !posts.isEmpty && !windows.contains { $0.complete }
                        && (retainedOlder || dropped || ((cachedLatest == nil || showsRecentPage) && windows.contains { $0.latest }))
                    if retainedContext || gapStart != nil { canLoadNewer = !posts.isEmpty }
                    if let gapStart {
                        missesLaterMessages = true
                        let wasAfterGap = timelineViewport.map { $0.postID > gapStart } == true
                        if wasAfterGap { timelineViewport = nil; timelineRecoveryAnchor = posts.last?.id }
                        // Somebody at the bottom, or in live messages after the gap, continues at the first unread message,
                        // as if they had opened the conversation now. Anyone reading older messages or with work open stays put.
                        // Sending or asking for the latest messages during this refresh still leads to the end.
                        let wantsLatest = latestHistoryScrollRevision != latestRevision
                        if !retainedContext, wantsLatest || wasAfterGap || timelineViewport?.atBottom != false, pendingLocation == nil, !isEditingMessage,
                           imageViewerPost == nil, !documentPreviewIsPresented {
                            loadedHistoryContentScope = historyContentScope(channel)
                            refreshFailed = false; refreshBoundary = nil
                            loadSelection(preservingThread: true, returningToLatest: wantsLatest, resumingAtUnread: !wantsLatest)
                            return
                        }
                    }
                    // No new navigation intent: current input/geometry and any
                    // unsaved editor keep their existing reader ownership.
                } else {
                    let anchor = location.map { $0.thread ?? $0.post }
                    let snapshot: [ChatPost]
                    let lookupFailed: Bool
                    var unread: (viewedAt: Double, page: ChatUnreadWindow)?
                    if let anchor {
                        (snapshot, lookupFailed) = try await api.context(channelID: channel.id, postID: anchor,
                                                                         requiresRoot: location?.thread != nil,
                                                                         retaining: retainedContextPosts)
                    } else {
                        var channel = channel
                        // The list still describes the time before the absence, and the messages may have been read elsewhere since.
                        if resumingAtUnread, let current = try? await api.channels().first(where: { $0.id == channel.id }) { channel = current }
                        try Task.checkCancellation()
                        if !returningToLatest { unread = try await unreadWindow(channel, using: api, afterGap: resumingAtUnread) }
                        if let unread { snapshot = unread.page.posts }
                        else { snapshot = try ChatHistoryWindow.validated(try await api.posts(channelID: channel.id), channelID: channel.id) }
                        lookupFailed = false
                        // Without a known place to continue, unseen messages must not be skipped.
                        if resumingAtUnread, keepLoadedPage, unread == nil, !hasViewed(snapshot, in: channel) { return }
                    }
                    try Task.checkCancellation()
                    guard historyReadIsCurrent(expected,epoch:epoch,encryptionEpoch:encryptionEpoch,channel:channel) else { return }
                    if keepLoadedPage {
                        // An editor or viewer opened on the retained rows owns its position.
                        guard !isEditingMessage, imageViewerPost == nil,
                              !documentPreviewIsPresented else { return }
                    }
                    if replacingLoadedPage { retireMainHistoryWindow() }
                    if let unread { newMessagesDivider.reopen(at: unread.viewedAt) }
                    let merged = reconcileHistory(snapshot, key: historyKey, includeNew: location == nil && unread?.page.hasLater != true, includeReplyUpdates: false,
                                                  retainingUpdateIDs: anchor.map { [$0] } ?? [])
                    // A deleted target can still be echoed by the server. Neither that row
                    // nor a late exact response may reopen the deleted thread.
                    posts = merged.filter { $0.id != anchor || ($0.delete_at ?? 0) == 0 }
                    if retainedContextPosts?.isEmpty ?? true {
                        canLoadOlder = anchor.map { ChatHistoryWindow.count(snapshot,before:$0) >= 15 } ?? unread?.page.hasEarlier ?? (snapshot.count >= 30)
                        canLoadNewer = (location != nil || unread?.page.hasLater == true) && !posts.isEmpty
                    }
                    scrollAnchorAtTop = (retainedAnchor != nil || unread != nil) && explicitLocation == nil
                    if let anchor, let location {
                        let found = posts.contains { $0.id == anchor }
                        let needsRetry = lookupFailed && !deletedPostIDs.contains(anchor)
                        let status: ContextStatus = found ? .available : (needsRetry ? .pending : .unavailable)
                        contextRequest = (historyViewportToken, location, status)
                        if found, location.thread == nil {
                            jumpHighlight = (channel.id, location.post, historyViewportToken, Date())
                        }
                        scrollPostID = ChatHistoryWindow.scrollTarget(near: anchor, in: posts)
                        timelineRecoveryAnchor = scrollPostID ?? anchor
                    } else if let unread, let target = newMessagesPostID ?? ChatHistoryWindow.scrollTarget(near: unread.page.firstUnreadID, in: posts) {
                        openedAtUnread = true
                        placingUnread = true
                        scrollPostID = target
                        timelineRecoveryAnchor = target
                    } else { scrollPostID = nil }
                    if returningToLatest || (resumingAtUnread && unread == nil),location == nil { latestHistoryScrollRevision = UUID() }
                }
                loadedHistoryContentScope = historyContentScope(channel)
                refreshFailed = false; historyInstalled = true
                refreshBoundary = nil; automaticPagingPaused = false
                checkThreadsOfDrafts(in: channel, using: api)
                var verifiedRoot: ChatPost?
                if continuingThread, threadReadRevision != navigationThreadRevision { return }
                if let location, let threadID = location.thread, let root = posts.first(where: { $0.id == threadID && !$0.isReply && ($0.delete_at ?? 0) == 0 }) {
                    await openThread(root, around: location.post == threadID ? nil : location.post, preservingPendingNavigation:true)
                } else if continuingThread {
                    // The authoritative context did not contain a usable parent.
                    threadEndedByItself = true
                    closeThread()
                } else if let retainedThread, threadGeneration == retainedThreadGeneration,
                          threadRoot?.id == retainedThread.id {
                    if let refreshed = posts.first(where: { $0.id == retainedThread.id }), (refreshed.delete_at ?? 0) > 0 {
                        applyPostDeletion(postID: refreshed.id, channelID: channel.id, rootID: nil)
                        return
                    }
                    let readKey = UUID()
                    canonicalReadKeys[retainedThread.id] = readKey
                    let root = try await api.exactContextPost(channelID: channel.id, postID: retainedThread.id, requiresRoot: true)
                    guard historyReadIsCurrent(expected,epoch:epoch,encryptionEpoch:encryptionEpoch,channel:channel), threadGeneration == retainedThreadGeneration,
                          threadRoot?.id == retainedThread.id else { return }
                    if canonicalReadKeys[retainedThread.id] == readKey {
                        guard let root else {
                            applyPostDeletion(postID: retainedThread.id, channelID: channel.id, rootID: nil)
                            return
                        }
                        if (root.delete_at ?? 0) > 0 {
                            applyPostDeletion(postID: root.id, channelID: channel.id, rootID: nil)
                            return
                        }
                        verifiedRoot = root
                        if let request = currentContextRequest, (request.location.thread ?? request.location.post) == root.id,
                           !posts.contains(where: { $0.id == root.id }) {
                            posts = ChatTimeline.merge(posts, [root], excluding: deletedPostIDs)
                        }
                        if posts.contains(where: { $0.id == root.id }) { applyCanonical(root, readKey: readKey) }
                        else { threadRoot = root }
                    }
                    await refreshOpenThreadPreservingReader()
                }
                if let retainedViewer {
                    await revalidateAttachmentViewer(retainedViewer, verifiedRoot: verifiedRoot, api: api, generation: expected)
                }
            } catch is CancellationError { }
            catch {
                guard generation == expected else { return }
                guard historyReadIsCurrent(expected,epoch:epoch,encryptionEpoch:encryptionEpoch,channel:channel) else { return }
                // Unread messages that were never shown must not be marked read with the next live one.
                if retainMain || (!keepLoadedPage && location == nil), !historyInstalled { refreshFailed = true }
                if let retainedViewer, !ChatReadReceiptRetry.isTransient(error) {
                    dismissAttachmentViewer(selectionID: retainedViewer.selectionID)
                }
                if continuingThread, threadReadRevision == navigationThreadRevision, !ChatReadReceiptRetry.isTransient(error) {
                    threadEndedByItself = true
                    closeThread()
                }
                if (replacingLoadedPage && !resumingAtUnread) || (retryLocation && keepLoadedPage), !ChatReadReceiptRetry.isTransient(error) {
                    discardMainHistoryWindow()
                    if let location {
                        viewingMessageContext = true
                        contextRequest = (historyViewportToken, location, .pending)
                    }
                }
                self.error = (error as? LocalizedError)?.errorDescription ?? NativeLocalizedStrings.text("Could not load messages.")
            }
        }
    }

    /// A notification held back while the person writes opens only from its notice, so nothing waits for it.
    private var notificationOpensNext: Bool { notificationRouting.pending != nil && !notificationHeldForTyping }
    private func discardPendingNavigation(keepingHeld: Bool = false) {
        notificationLookupFailed = false
        if !keepingHeld || !notificationHeldForTyping { notificationRouting.discardPending() }
        pendingLocation = nil
    }

    func selectConversation(_ channelID:Int64?) {
        guard !isEditingMessage else {
            error = "Finish editing your message before opening another conversation."
            messageEditErrorSession = messageEditorScope?.id
            return
        }
        guard channelID != selection else { if channelID != nil { chooseOpenConversation() }; return }
        discardPendingNavigation()
        selection = channelID
    }

    @discardableResult
    func navigateToMessage(channelID: Int64, postID: Int64, threadID: Int64? = nil) -> Bool {
        navigate(to: (channelID, postID, threadID == postID ? nil : threadID))
    }

    func loadPendingLocationOnAppearance() {
        // A cold notification can select its channel before SwiftUI starts observing selection.
        guard connected, let location = pendingLocation, selection == location.channel,
              !isEditingMessage, canRead(location.channel) else { return }
        loadSelection()
    }

    func navigateToThread(_ root: ChatPost, replyID: Int64?) -> Bool {
        guard !root.isReply, (root.delete_at ?? 0) == 0, !deletedPostIDs.contains(root.id), canRead(root.channel_id) else { return false }
        return navigate(to: (root.channel_id, replyID ?? root.id, root.id))
    }

    private func navigate(to location: MessageLocation) -> Bool {
        guard channels.contains(where: { $0.id == location.channel }) else { return false }
        guard !isEditingMessage else {
            error = NativeLocalizedStrings.text("Finish editing the current message before opening a conversation.")
            messageEditErrorSession = messageEditorScope?.id
            return false
        }
        guard unfinishedWork == nil else {
            error = NativeLocalizedStrings.text("Finish or close your unsent work before opening a conversation.")
            return false
        }
        discardPendingNavigation()
        pendingLocation = location
        if selection == location.channel {
            // A thread that is still to be opened takes the keyboard itself.
            if location.thread == nil { chooseOpenConversation() } else { movedByApp = false }
            if let thread = location.thread, threadRoot?.id == thread { threadFocusRequests.send() }
            loadSelection()
        } else { selection = location.channel }
        return true
    }

    func checkNewerMessages(reader: UUID, after boundary: Int64) async {
        guard historyViewportToken == reader, pageEndsEarly, canLoadNewer, !loadingHistory,
              posts.last?.id == boundary, let channel = selectedChannel, canRead(channel.id), let api = client else { return }
        let expected = generation, epoch = connectionGeneration, encryptionEpoch = encryptionGeneration
        let key = beginHistoryRead()
        defer { historyReadUpdates[key] = nil }
        // An inconclusive check leaves manual forward paging available.
        guard let hasMore = try? await api.hasPost(after: boundary, in: channel.id), !Task.isCancelled,
              historyReadIsCurrent(expected, epoch: epoch, encryptionEpoch: encryptionEpoch, channel: channel),
              historyViewportToken == reader, pageEndsEarly, !loadingHistory, posts.last?.id == boundary,
              !hasMore, !hasNewerMainUpdate(key: key, after: boundary) else { return }
        canLoadNewer = false
        leaveMessageContextAtEnd()
    }

    /// Nothing newer exists than the page around a chosen message, so it is the latest page: it can be
    /// read to its end and later messages join it. A message that could not be shown keeps its notice.
    private func leaveMessageContextAtEnd() {
        guard viewingMessageContext, !canLoadNewer, !posts.isEmpty, !messageContextUnavailable,
              currentContextRequest?.status != .pending else { return }
        contextRequest = nil
        viewingMessageContext = false
    }

    func loadOlder() async { await loadHistoryPage(newer:false) }
    func loadNewer() async { await loadHistoryPage(newer:true) }

    /// Loads while scrolling. `still` returns once an older page can be added without moving a scroll in progress.
    func loadHistoryWhileScrolling(newer: Bool, still: @escaping () async -> Void) async {
        guard canLoadHistoryWhileScrolling(newer: newer) else { return }
        await loadHistoryPage(newer: newer, still: still)
    }
    func canLoadHistoryWhileScrolling(newer: Bool) -> Bool {
        connected && client != nil && !loadingHistory && !automaticPagingPaused && !refreshFailed && !placingUnread && !isEditingMessage
            && (newer ? pageEndsEarly && canLoadNewer : canLoadOlder)
    }
    /// A page that failed waits for the button, so that scrolling cannot repeat the request.
    private var automaticPagingPaused = false
    private var pagingGeneration: Int?
    /// One more page is being added to the history on screen.
    var pagingHistory: Bool { loadingHistory && pagingGeneration == generation }

    private func loadHistoryPage(newer:Bool, still: (() async -> Void)? = nil) async {
        guard !loadingHistory, (!newer || (pageEndsEarly && canLoadNewer)),
              let channel = selectedChannel,canRead(channel.id),let api = client,
              let edge = newer ? posts.last?.id : posts.first?.id else { return }
        let expected = generation,epoch = connectionGeneration,encryptionEpoch = encryptionGeneration
        pagingGeneration = expected
        // An unrelated message stays until somebody asks for the page themselves.
        loadingHistory = true;if still == nil { error = nil }
        let historyKey = beginHistoryRead()
        defer {
            historyReadUpdates[historyKey] = nil
            if generation == expected { loadingHistory = false }
        }
        do {
            let (result, boundary) = try await readingPage(around: edge, among: posts, while: {
                historyReadIsCurrent(expected,epoch:epoch,encryptionEpoch:encryptionEpoch,channel:channel)
            }) { boundary in
                newer ? try await api.newerPosts(channelID:channel.id,after:boundary) : try await api.posts(channelID:channel.id,before:boundary)
            }
            try Task.checkCancellation()
            guard historyReadIsCurrent(expected,epoch:epoch,encryptionEpoch:encryptionEpoch,channel:channel) else { return }
            let snapshot = try ChatHistoryWindow.validated(result,channelID:channel.id)
            if boundary != edge { removeRows(posts, missingFrom: snapshot) }
            let directional = snapshot.filter { newer ? $0.id > boundary : $0.id < boundary }
            if !newer, let still {
                await still()
                guard historyReadIsCurrent(expected,epoch:epoch,encryptionEpoch:encryptionEpoch,channel:channel) else { return }
            }
            automaticPagingPaused = false
            // Preserve canonical changes received while the page was in flight;
            // never reintroduce the inclusive boundary or a confirmed deletion.
            let additions = reconcileHistory(directional,key:historyKey,includeNew:false,includeReplyUpdates:false)
            // Paging can take time. Preserve where the reader is now, rather
            // than undoing a scroll made while this request was in flight.
            let viewport = timelineViewport?.postID
            posts = ChatTimeline.merge(posts,additions,excluding:deletedPostIDs)
            if newer {
                // The last bottom report describes the page before these rows.
                if posts.last?.id != boundary { placingUnread = true }
                canLoadNewer = directional.count >= 30 || hasNewerMainUpdate(key: historyKey, after: posts.last?.id ?? boundary)
            }
            else { canLoadOlder = directional.count >= 30 }
            // The readers keep the place themselves. Only the button also asks for the first visible message.
            if still == nil,viewingMessageContext,let viewport,posts.contains(where:{ $0.id == viewport }) {
                scrollAnchorAtTop = true;scrollPostID = viewport
            }
            if newer { leaveMessageContextAtEnd() }
        } catch is CancellationError {} catch {
            guard historyReadIsCurrent(expected,epoch:epoch,encryptionEpoch:encryptionEpoch,channel:channel) else { return }
            automaticPagingPaused = true
            self.error = (error as? LocalizedError)?.errorDescription ?? NativeLocalizedStrings.text("Could not load more messages.")
        }
    }
    func signOutLocally() {
        sessionRestore.cancel(); waitingForServer = false
        guestManagement.deactivate()
        encryptionChanges.deactivate()
        archiveDeletions.deactivate()
        draftSaveTask?.cancel(); draftSaveTask = nil
        var draftClearFailed = false
        do { try draftStore?.clear() } catch { draftClearFailed = true }
        draftStore?.deactivate(); threadDraftChannelIDs = [:]
        draftRecoveryNotice = draftClearFailed ? "Signed out, but saved drafts could not be removed from this Mac. They may return when you sign in again." : nil
        emojiRecentSync.attach(nil)
        resetQuickSwitchState()
        resetBotSubscriptionState()
        resetBotActionRecovery()
        resetSlashRecovery()
        scheduleClock = nil
        resetScheduledCreationRecovery()
        resetPollCreationRecovery()
        resetPromotionRecovery()
        resetCalendarCreationRecovery()
        resetForwardRecovery()
        resetInvitationRecovery()
        resetEncryptedCreationRecovery()
        resetAdministratorStatus()
        webhookBusy = false; uncertainWebhookIDs = []; uncertainWebhookCreates = []; uncertainWebhookRotations = [:]; encryptionReminders = [:]
        webhookActionJournal.deactivate();webhookRecoveryScope = nil;pendingWebhookActions = [:];webhookRecoveryError = nil
        slashCommandRequest = nil; slashBusy = false; uncertainSlashInvocations = []
        botActionsPending = []; uncertainBotActions = [:]; botActionStatus = [:]
        pendingPromotions = [:]
        calendarDetectionTask?.cancel(); calendarDetectionTask = nil; calendarDetectionRetryDate = .distantPast; notificationReads = []; calendarDetection = nil; calendarSettingsBusy = false; calendarSettingsNeedRefresh = false; calendarPreferenceReadRevision = UUID(); calendarBusy = false; uncertainCalendarPosts = []
        stickers.attach(nil);avatars.attach(nil);profileRefreshTask?.cancel();profileRefreshTask = nil;channelMemberIDs = [:]
        messageEditPolicy = nil; hidesLinkPreviews = true; allowsReadStatus = false; serverPolicy = .unknown; displaySettingsRevision = UUID()
        activeMessageEditor = nil; messageEditorScope = nil
        lockEncryption(reload: false)
        disconnectLive()
        connectionGeneration += 1
        pendingMessageActions.removeAll();postHashtagsNeedRefresh = [];pinStateNeedsRefresh = [];collectionWatches = [:];launcherBusy = false;launcherNeedsRefresh = false;regionalSettingsBusy = false;regionalSettingsNeedRefresh = false;regionalDisplay = nil;pairedDevicesBusy = false;pairedDevicesNeedRefresh = false;profileEditingBusy = false;profileEditingNeedsRefresh = false;manualPresenceBusy = false;manualPresenceNeedsRefresh = false;emojiPreferences.activate(scope: nil);nameSettings = nil;nameSettingsBusy = false;nameSettingsNeedRefresh = false;nameReadRevision = UUID();sidebarSettings = nil;sidebarSettingsBusy = false;sidebarSettingsNeedRefresh = false;sidebarAnchor = nil;sidebarReadRevision = UUID();appearanceSettings = nil;appearanceSettingsBusy = false;appearanceSettingsNeedRefresh = false;appearanceReadRevision = UUID();channelAlertsBusy = false;channelAlertsNeedRefresh = [];notificationPreferencesBusy = false;notificationPreferencesNeedRefresh = false;scheduleBusy = false;reminderBusy = false;conversationOrganizationBusy = false;unresolvedOrganization = [];unresolvedMembership = [];unresolvedChannelDetails = [];pendingHistoryArchives = [:];pendingChannelClosures = [:];knownClosedChannelIDs = [];channelActionRecoveryError = nil;channelActionScope = nil;channelActionJournal.deactivate();reminderRevision = UUID()
        cancelTransfers()
        closeThread()
        connecting = false
        generation += 1
        historyTask?.cancel()
        client = nil
        loadingHistory = false
        account = nil
        currentUserID = nil
        connected = false
        selection = nil
        channels = []; posts = []; names = [:]; channelNames = [:]; readThroughByChannel = [:]; visits = .init()
        pendingMessages = []; deliveryChecks = .init(); slashReplies = []; recoveredThreadEdits = []; titlesOfUnsentText = [:]; textLossApproved = []; checkedDraftThreads = []; longMessageSnippetDrafts = [:]
        drafts = [:];pollDrafts = [:];pollAttachments = [:];pollAttachmentOwner = nil;snippetDrafts = [:];scheduleDrafts = [:];independentScheduleDrafts = [:];scheduledEditAttempts = [:]; threadDrafts = [:]; threadRoot = nil; replies = []
        accountDisplay = ""
        directory = []
        channelPermissions = nil
        notificationReplies.removeAll { $0.destination.accountScope == notificationRouting.activeScope }
        unsentReplies = []
        notificationRouting.signOut()
        pendingLocation = nil
        contextRequest = nil
        error = nil
        notifications.reset()
    }

    /// One piece of text that was written and not sent.
    private struct UnsentText: Hashable {
        /// The same words in two places count twice.
        let place: String
        let text: String
        let channelID: Int64?
        /// It would not come back when the app is opened again.
        let lostOnQuit: Bool
        /// Only text in encrypted conversations, and only while they are unlocked.
        let lostOnLock: Bool
    }
    /// Every place that holds text which was written and not sent. Signing out removes all of it.
    /// The questions before quitting, locking and signing out read only this list, so a new place has to be added here.
    private var unsentTexts: [UnsentText] {
        var found: [UnsentText] = []
        func add(_ place: String, _ text: String?, in channelID: Int64? = nil, saved: Bool = false, encrypted: Bool = false) {
            guard let text, text.contains(where: { !$0.isWhitespace }) else { return }
            found.append(.init(place: place, text: text, channelID: channelID, lostOnQuit: !saved, lostOnLock: encrypted))
        }
        func isSaved(_ channelID: Int64, _ rootID: Int64?) -> Bool {
            draftStore == nil || savedDraftKeys.contains(NativeDraftStore.Entry(channelID: channelID, rootID: rootID, text: "").key)
        }
        for (id, text) in drafts {
            let encrypted = encryptedDraftChannels.contains(id)
            add("message \(id)", text, in: id, saved: !encrypted && isSaved(id, nil), encrypted: encrypted)
        }
        for (root, text) in threadDrafts {
            let encrypted = encryptedDraftThreads.contains(root), channelID = threadDraftChannelIDs[root]
            add("reply \(root)", text, in: channelID, saved: !encrypted && isSaved(channelID ?? 0, root), encrypted: encrypted)
        }
        for (place, kept) in lockedDrafts { add("locked \(place.channelID) \(place.rootID ?? 0)", kept.text, in: place.channelID) }
        for message in pendingMessages {
            add("sending \(message.id)", message.text, in: message.channelID, saved: !message.encrypted && isSaved(message.channelID, message.rootID), encrypted: message.encrypted)
        }
        if let command = submittedSlashCommand { add("command \(command.id)", command.text, in: command.channelID, saved: isSaved(command.channelID, command.rootID)) }
        for reply in notificationReplies { add("notification \(reply.id)", reply.text, in: reply.destination.channelID, saved: draftStore != nil && !losesNotificationReply(reply.destination)) }
        for batch in uploads.jobs.map(\.batch) + [attachmentBatch].compactMap({ $0 }) {
            add("files \(batch.id)", batch.writtenText, in: batch.channelID, saved: !batch.encrypted && isSaved(batch.channelID, batch.rootID), encrypted: batch.encrypted)
        }
        // Quitting asks about the open edit by itself.
        if let scope = messageEditorScope { add("edit \(scope.id)", scope.unsavedText?(), in: scope.channel, saved: true, encrypted: scope.encrypted) }
        for edit in recoveredThreadEdits { add("recovered \(edit.id)", edit.text, in: edit.channelID, encrypted: edit.encrypted) }
        for (id, poll) in pollDrafts { add("poll \(id)", ([poll.question] + poll.choices.map(\.text)).joined(separator: "\n"), in: id) }
        for id in pollAttachments.keys { add("poll file \(id)", "attached", in: id) }
        for (key, snippet) in snippetDrafts { add("snippet " + key, snippet.caption + "\n" + snippet.content, in: key.split(separator: ":").first.flatMap { Int64($0) }) }
        for (key, snippet) in longMessageSnippetDrafts { add("long message " + key, snippet.caption + "\n" + snippet.content) }
        if let pastedSnippet { add("pasted \(pastedSnippet.id)", pastedSnippet.draft.content, in: pastedSnippet.channelID) }
        // A copy of the message is not lost: that text was sent, or changed in the message box.
        for (id, draft) in scheduleDrafts where draft.message != drafts[id] && draft.message != draft.sourceComposerText { add("schedule \(id)", draft.message, in: id) }
        for (id, draft) in independentScheduleDrafts { add("new schedule \(id)", draft.message, in: id) }
        for (id, attempts) in scheduledEditAttempts { for attempt in attempts.values { add("schedule edit \(attempt.id)", attempt.draft.message, in: id) } }
        for (id, work) in unfinishedEditors where work != .openEditor { add("editor \(id)", "open", in: selection) }
        return found
    }
    /// Work that signing out would remove, including encrypted drafts that are never saved to disk.
    var hasUnsentDrafts: Bool { isEditingMessage || !unsentTexts.isEmpty }
    /// What quitting would remove: one number for each text, to ask about it once, and the names of the conversations.
    var textLostOnQuit: (texts: Set<Int>, conversations: [String]) {
        let lost = unsentTexts.filter(\.lostOnQuit)
        let names = Set(lost.compactMap(\.channelID)).compactMap { id in channelsByID[id].map(title) ?? titlesOfUnsentText[id] }
        return (Set(lost.map(\.hashValue)), Set(names).sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending })
    }
    /// A reply to an encrypted conversation is never written to disk, not even when it waits for the connection.
    private func losesNotificationReply(_ destination: ChatNotificationDestination) -> Bool {
        connected && destination.accountScope == notificationRouting.activeScope
            ? channelsByID[destination.channelID]?.encrypted ?? destination.encrypted : destination.encrypted
    }

    enum SignOutOutcome { case notStarted, signedOut, denied, unconfirmed }

    /// Nothing may be typed meanwhile, because the drafts are removed at the end.
    @Published private(set) var signingOut = false

    @discardableResult
    func signOutNativeSession(removeSavedAccount: (ChatAccount) async throws -> Void = ChatAccountKeychain.removeAsync(ifMatching:)) async -> SignOutOutcome {
        guard canRevokeSession, !sending, !connecting, let api = client, let account else { return .notStarted }
        connecting = true; signingOut = true
        defer { signingOut = false }
        let expected = connectionGeneration
        defer { if expected == connectionGeneration { connecting = false } }
        do {
            do { try await api.revokeSession() }
            catch let error as ChatAPIError where error.isExpiredSession {
                // An already expired session no longer needs revoking.
            }
            guard expected == connectionGeneration else { return .notStarted }
            return await removeSessionFromMac(account, expected: expected, removeSavedAccount: removeSavedAccount)
        } catch {
            guard expected == connectionGeneration else { return .notStarted }
            switch error {
            case ChatAPIError.server(105), ChatAPIError.http(403):
                self.error = NativeLocalizedStrings.text("Synology denied the sign-out request. You are still connected.")
                return .denied
            default:
                self.error = "Could not confirm sign-out. You are still connected; try again when the server is available."
                return .unconfirmed
            }
        }
    }

    /// Only for a person who chose to leave the server session to expire.
    func signOutOnThisMac(removeSavedAccount: (ChatAccount) async throws -> Void = ChatAccountKeychain.removeAsync(ifMatching:)) async {
        guard canRevokeSession, !sending, !connecting, let account else { return }
        connecting = true; signingOut = true
        defer { signingOut = false }
        let expected = connectionGeneration
        defer { if expected == connectionGeneration { connecting = false } }
        _ = await removeSessionFromMac(account, expected: expected, removeSavedAccount: removeSavedAccount)
    }

    private func removeSessionFromMac(_ account: ChatAccount, expected: Int,
                                      removeSavedAccount: (ChatAccount) async throws -> Void) async -> SignOutOutcome {
        var warning: String?
        switch account.sessionStorage {
        case .keychain:
            do { try await removeSavedAccount(account) }
            catch { warning = "Signed out, but your session could not be removed from this Mac. Choose “Forget last session” in the sign-in window." }
        case .memory: break
        }
        guard expected == connectionGeneration else { return .notStarted }
        signOutLocally()
        // Loading history clears `error`, and closing the conversation does that at once.
        if let warning { showNotice(.init(kind: .signIn, text: warning)) }
        return .signedOut
    }

    func prepareForTermination() { stopWaitingForServer(); dismissAttachmentBatch(); storeNotificationReplies(); draftStore?.deactivate(); cancelTransfers();lockEncryption(reload:false);disconnectLive() }

    private func restoreRecoverableDrafts(scope: String?) {
        savedDraftKeys = []
        guard let draftStore, let scope else { return }
        restoringDrafts = true
        defer { restoringDrafts = false }
        do {
            let saved = try draftStore.activate(scope: scope)
            let readable = Set(channels.filter { !$0.encrypted && $0.is_closed != true && !knownClosedChannelIDs.contains($0.id) }.map(\.id))
            for item in saved where readable.contains(item.channelID) {
                if let root = item.rootID {
                    if threadDrafts[root] == nil { threadDrafts[root] = item.text }
                    threadDraftChannelIDs[root] = item.channelID
                } else if drafts[item.channelID] == nil { drafts[item.channelID] = item.text }
                let place = NativeDeliveryChecks.Place(channelID: item.channelID, rootID: item.rootID)
                if let attempt = item.attempt, deliveryChecks.attempts[place] == nil,
                   (item.rootID.map { threadDrafts[$0] } ?? drafts[item.channelID]) == item.text { deliveryChecks.add(attempt, to: place) }
            }
            try saveRecoverableDrafts(in: draftStore)
        } catch {
            draftRecoveryNotice = NativeLocalizedStrings.text("Saved drafts could not be restored. New drafts will stay in memory for this session.")
        }
    }
    private func saveRecoverableDrafts(in store: NativeDraftStore) throws {
        savedDraftKeys = []
        let entries = recoverableDraftEntries(), saved = NativeDraftStore.fitting(entries)
        try store.replace(saved)
        savedDraftKeys = Set(saved.map(\.key))
        draftRecoveryNotice = saved.count == entries.count ? nil
            : NativeLocalizedStrings.text("Some of your unsent text is too long to be saved on this Mac. Quitting removes it.")
    }
    private func recoverableDraftEntries() -> [NativeDraftStore.Entry] {
        let allowed = Set(channels.filter { !$0.encrypted && $0.is_closed != true && !knownClosedChannelIDs.contains($0.id) }.map(\.id))
        // A message on its way is still a draft until the server confirms it.
        var drafts = self.drafts, threadDrafts = self.threadDrafts, attempts = deliveryChecks.attempts
        for message in pendingMessages.reversed() where !message.encrypted {
            if let root = message.rootID { threadDrafts[root] = message.text(before: threadDrafts[root] ?? "") }
            else { drafts[message.channelID] = message.text(before: drafts[message.channelID] ?? "") }
            if let attempt = message.attempt ?? message.earlier { attempts[message.place] = attempt }
        }
        if let command = submittedSlashCommand {
            if let root = command.rootID { if (threadDrafts[root] ?? "").isEmpty { threadDrafts[root] = command.text } }
            else if (drafts[command.channelID] ?? "").isEmpty { drafts[command.channelID] = command.text }
        }
        // The same is true of text that left as the caption of a file.
        for batch in uploads.jobs.map(\.batch) + [attachmentBatch].compactMap({ $0 }) where !batch.encrypted {
            guard let text = batch.writtenText else { continue }
            if let attempt = deliveryDoubt(of: batch, in: text) { attempts[.init(channelID: batch.channelID, rootID: batch.rootID)] = attempt }
            if let root = batch.rootID { threadDrafts[root] = NativeUploadQueue.text(text, before: threadDrafts[root] ?? "") }
            else { drafts[batch.channelID] = NativeUploadQueue.text(text, before: drafts[batch.channelID] ?? "") }
        }
        let main = drafts.compactMap { id, text -> NativeDraftStore.Entry? in
            guard allowed.contains(id), !encryptedDraftChannels.contains(id), !text.isEmpty else { return nil }
            return .init(channelID: id, rootID: nil, text: text, attempt: attempts[.init(channelID: id, rootID: nil)])
        }
        let replies = threadDrafts.compactMap { root, text -> NativeDraftStore.Entry? in
            guard let channel = threadDraftChannelIDs[root], allowed.contains(channel), !encryptedDraftThreads.contains(root),
                  !text.isEmpty else { return nil }
            return .init(channelID: channel, rootID: root, text: text, attempt: attempts[.init(channelID: channel, rootID: root)])
        }
        return main + replies
    }
    private func persistRecoverableDrafts() {
        guard !restoringDrafts, draftStore?.scope != nil else { return }
        draftSaveTask?.cancel()
        draftSaveTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(nanoseconds: 350_000_000); try Task.checkCancellation() }
            catch { return }
            self?.flushRecoverableDrafts()
        }
    }
    /// Flush before quit/reconnect; observer persistence also removes acknowledged sent captions.
    func flushRecoverableDrafts() {
        draftSaveTask?.cancel(); draftSaveTask = nil
        guard !restoringDrafts, let draftStore, draftStore.scope != nil else { return }
        do { try saveRecoverableDrafts(in: draftStore) }
        catch { draftRecoveryNotice = NativeLocalizedStrings.text("Drafts could not be saved on this Mac. Quitting may lose your latest changes.") }
    }

    func previewDidDisappear() {
        updateWindowVisibility(false, applicationActive: false)
        updateReadingVisibility(active: false, atBottom: false)
        updateThreadReadingVisibility(active: false, atBottom: false)
        // Keep unread badges and live state current while the window is closed,
        // including when alert delivery is disabled.
    }

    func disconnectLive() {
        liveStartRetry?.cancel(); liveStartRetry = nil
        presenceRefresh?.cancel(); presenceRefresh = nil
        accountReads?.cancel(); accountReads = nil
        memberReadIDs.removeAll()
        changedMemberships.removeAll()
        trustsListedMembers = true; signInMemberReads = nil; signInMemberTask = nil
        parkedMemberReads.removeAll(); failedSidebarRefreshes = 0; sidebarRetryID = nil
        readState?.stop(); readState = nil
        threadReadState?.stop(); threadReadState = nil
        visibleChannelID = nil; visibleThreadTarget = nil
        live?.stop()
        live = nil
        stopWatchingNetwork?(); stopWatchingNetwork = nil
        routeCheck?.task.cancel(); routeCheck = nil
        sidebarRefreshTask?.cancel(); sidebarRefreshTask = nil; sidebarRefreshID = nil
        sidebarNotificationLookup = nil; sidebarRefreshAfterLookup = false; notificationLookupFailed = false
        for task in eventTasks.values { task.cancel() }
        eventTasks = [:]
        canonicalReadKeys.removeAll()
        historyReadUpdates.removeAll()
    }

    func resyncAfterConnection() {
        guard connected, client != nil else { return }
        thumbnailReadGeneration += 1
        avatars.retryFailures(); stickers.retryMissing()
        scheduleProfileRefresh()
        emojiRecentSync.refresh()
        // A replacement socket does not replay missed changes. Retire reads from
        // the previous transport before asking open collections for fresh pages.
        // The members that sign-in is still reading are as fresh as those it has just read, so those reads go on.
        let signIn = signInMemberTask.flatMap { eventTasks[$0.id] == nil ? nil : $0 }
        for (id, task) in eventTasks where id != signIn?.id && !notificationTaskIDs.contains(id) { task.cancel() }
        eventTasks = eventTasks.filter { $0.key == signIn?.id || notificationTaskIDs.contains($0.key) }; canonicalReadKeys.removeAll()
        memberReadIDs = memberReadIDs.filter { signIn?.requests[$0.key] == $0.value }
        parkedMemberReads = parkedMemberReads.filter { memberReadIDs[$0.key] == $0.value }; sidebarRetryID = nil
        let justRead = signInMemberReads?.filter { Date().timeIntervalSince($0.value) < 60 } ?? [:]
        signInMemberReads = nil; signInMemberTask = nil
        changedMemberships.formUnion(channels.map(\.id).filter { justRead[$0] == nil && memberReadIDs[$0] == nil })
        refreshDisplaySettings()
        refreshSidebarSettingsInBackground()
        refreshAppearanceSettingsInBackground()
        refreshNameSettingsInBackground()
        refreshChannelPermissionsInBackground()
        refreshRegionalDisplayInBackground()
        refreshSnooze()
        readState?.stop()
        threadReadState?.stop(); threadReadState = nil
        if let api = client, let id = live?.connectionID {
            let state = ChatReadState(api: api, connectionID: id)
            state.onRead = { [weak self] _ in self?.refreshChannels() }
            readState = state
            let threadState = ChatThreadReadState(api: api)
            threadState.onRead = { [weak self] _ in self?.refreshChannels() }
            threadReadState = threadState
        }
        // Replies may have been missed. Until they are read again, the open thread is not marked read.
        if threadRoot != nil, !threadIncomplete { threadIncomplete = true; threadRefreshBoundary = replies.last?.id }
        holdNotificationIfTyping()
        // Reload authoritative recent history on every connection; do not assume event replay exists.
        // Only a notification that opened something replaces that. Looking up its conversation can still fail.
        let open = selection, before = generation
        if !openPendingNotification() || (open != nil && selection == open && generation == before) {
            loadSelection(preservingThread: true,preservingViewport:true)
        }
        sendNotificationReplies()
        let reads = notificationReads; notificationReads = []
        for destination in reads { Task { await markNotificationRead(destination) } }
        // A conversation that was closed can have been opened again meanwhile. The new list says which ones exist.
        if !knownClosedChannelIDs.isEmpty { knownClosedChannelIDs = [] }
        refreshChannels(interrupting: true)
        searchMemory.markStale(keepingRows: true)
        collectionResyncs.send(connectionGeneration)
    }

    #if DEBUG
    func suspendLiveForProbe() { live?.stop() }
    #endif

    func updateWindowVisibility(_ visible: Bool, applicationActive: Bool, applicationHidden: Bool = false) {
        windowIsVisible = visible
        updateWindowActivity(applicationActive, applicationHidden: applicationHidden)
    }

    func updateWindowActivity(_ active: Bool, applicationHidden: Bool = false) {
        // AppKit can leave the app active after its last window closes. Late
        // focus observers must not advertise that closed window as an active user.
        windowIsActive = active && !applicationHidden && windowIsVisible
        live?.setUserActive(windowIsActive)
    }

    func updateReadingVisibility(active: Bool, atBottom: Bool) {
        readLog.notice("Read visibility active=\(active, privacy: .public) bottom=\(atBottom, privacy: .public) live=\(self.canInteract, privacy: .public) loading=\(self.loadingHistory, privacy: .public) context=\(self.viewingMessageContext, privacy: .public) thread=\(self.threadRoot != nil, privacy: .public) coordinator=\(self.readState != nil, privacy: .public)")
        visibleChannelID = active && atBottom && !loadingHistory && !holdsReadMarks && imageViewerPost == nil && !documentPreviewIsPresented && !conversationLibraryVisible && attachmentBatch == nil && !preparingComposerAttachment ? selection : nil
        updateNewMessagesDivider()
        let target: ChatReadState.Target?
        if active, atBottom, canInteract, !loadingHistory, !holdsReadMarks, imageViewerPost == nil,!documentPreviewIsPresented, !conversationLibraryVisible,attachmentBatch == nil,!preparingComposerAttachment,
           selectedChannel.map({ canRead($0.id) }) == true, let id = selection, let latest = posts.map(\.create_at).max(),
           latest.isFinite, latest >= 0, latest < Double(Int64.max) {
            let watermark = selectedChannel?.last_view_at ?? 0
            let timestamp = max(latest, watermark.isFinite && watermark >= 0 && watermark < Double(Int64.max) ? watermark : 0)
            target = .init(channelID: id, timestamp: Int64(timestamp))
        } else { target = nil }
        readState?.update(target)
    }

    func updateThreadReadingVisibility(active: Bool, atBottom: Bool) {
        let target: ChatThreadReadState.Target?
        if active, atBottom, canInteract, !loadingThread, !threadIncomplete, !threadViewingContext, imageViewerPost == nil,!documentPreviewIsPresented, !conversationLibraryVisible,attachmentBatch == nil,!preparingComposerAttachment,
           let root = threadRoot, root.channel_id == selection, selectedChannel.map({ canRead($0.id) }) == true {
            target = .init(channelID: root.channel_id, rootID: root.id, lastPostID: replies.last?.id ?? root.id)
        } else { target = nil }
        visibleThreadTarget = target
        threadReadState?.update(target)
    }

    private func updateDockBadge() {
        // The normal wrapper owns its own Dock presentation. Only the standalone
        // API preview manages this label, including when its window is closed.
        guard NativeChatAppConfiguration.standalone else { return }
        let count = ChatSidebarProjection.badgeCount(channels, blockedBots: blockedBotIDs)
        notifications.updateBadge(count)
    }

    func testNotification() {
        guard notificationsEnabled else { return }
        notificationDiagnosticState = .submittingTest
        notifications.deliver(.init(channelID: selection ?? 0,
            postID: -Int64(Date().timeIntervalSince1970 * 1000), threadID: nil,
            title: "Synology Chat", body: notifications.testMessageBody, sound: true))
    }

    func toggleNotifications(restoreOnly: Bool = false) async {
        guard connected else { return }
        if restoreOnly && notificationsEnabled { return }
        let expected = connectionGeneration
        let attempt = UUID()
        notificationToggleID = attempt
        if notificationsEnabled { notifications.disable() }
        else {
            notifications.activateAccount(scope: notificationRouting.activeScope)
            if !restoreOnly { notificationsAwaitMacOS = true; dismissNotices(.notifications) }
            await notifications.enable(requestPermission: !restoreOnly)
        }
        if notificationToggleID == attempt { notificationsAwaitMacOS = false }
        guard expected == connectionGeneration, notificationToggleID == attempt, !Task.isCancelled else { return }
        notificationsEnabled = notifications.isEnabled
        notificationsBlocked = notifications.isBlocked
        // Restoring at sign-in is not a choice, so what macOS allows today must not replace the saved one.
        if !restoreOnly { notificationDefaults?.set(notificationsEnabled, forKey: "nativePreviewNotificationsEnabled") }
        configureNotificationCallbacks()
    }

    /// Asked once. The choice can still be changed from the bell or in Settings.
    func declineNotifications() { notificationDefaults?.set(false, forKey: "nativePreviewNotificationsEnabled") }

    func refreshNotificationPermission() async { await notifications.refreshPermission() }

    func prepareNotificationWindow(reveal: @escaping () -> Void) {
        revealWindow = reveal
        configureNotificationCallbacks()
        notifications.prepareForResponses()
    }

    private func configureNotificationCallbacks() {
        notifications.onPermissionChange = { [weak self] in
            guard let self else { return }
            notificationsBlocked = notifications.isBlocked
        }
        notifications.onDelivery = { [weak self] result in self?.notificationDiagnosticState = result }
        notifications.onOpen = { [weak self] destination in
            self?.receiveNotification(destination)
        }
        notifications.onReply = { [weak self] in self?.replyFromNotification($0, text: $1) }
        notifications.onMarkRead = { [weak self] destination in Task { await self?.markNotificationRead(destination) } }
    }

    func receiveNotification(_ destination: ChatNotificationDestination) {
        guard notificationRouting.receive(destination) else { return }
        notificationLookupFailed = false; notificationHeldForTyping = false
        textAtWaitingClick = liveStatus == .live ? nil : composerText
        revealWindow?()
        if isEditingMessage { error = "A notification is waiting. Finish editing your message to open it." }
        // The open sheet shows this instead, because it covers the main window.
        // Without a connection the conversation says that the message opens later.
        else if unfinishedWork != nil || liveStatus != .live { objectWillChange.send() }
        _ = openPendingNotification()
    }

    private var composerText: String { draft + "\n" + replyDraft }
    /// Somebody who began to write after the click is asked before another conversation opens.
    private func holdNotificationIfTyping() {
        guard let before = textAtWaitingClick else { return }
        textAtWaitingClick = nil
        let now = composerText
        if now != before, now.contains(where: { !$0.isWhitespace }) { notificationHeldForTyping = true }
    }
    func dismissHeldNotification() {
        discardPendingNavigation(); notificationHeldForTyping = false
    }
    func openHeldNotification() {
        notificationHeldForTyping = false
        _ = openPendingNotification()
    }

    @discardableResult
    func openPendingNotification() -> Bool {
        routePendingNotification(usingFreshChannels:false)
    }

    @discardableResult
    private func routePendingNotification(usingFreshChannels: Bool, botAccess: Bool? = nil) -> Bool {
        guard connected, liveStatus == .live, unfinishedWork == nil, !notificationHeldForTyping, let location = notificationRouting.pending,
              notificationRouting.activeScope == location.accountScope else { return false }
        notificationLookupFailed = false
        let channel = channels.first { $0.id == location.channelID && $0.is_joined != false && $0.is_closed != true }
        let needsLookup = (channel == nil && !usingFreshChannels) || (channel?.type == "chatbot" && botAccess == nil)
        if needsLookup && !knownClosedChannelIDs.contains(location.channelID) {
            refreshChannels(checking:location)
            return true
        }
        guard notificationRouting.takePending() != nil else { return false }
        guard let channel, !knownClosedChannelIDs.contains(channel.id),
              channel.type != "chatbot" || (botAccess == true && canRead(channel.id)) else {
            openLastConversation()
            // A notice stays when the conversation that opens instead loads its history.
            showNotice(.init(kind: .conversation, text: NativeLocalizedStrings.text("This notification's conversation is no longer available.")))
            return true
        }
        notificationRoute = UUID()
        navigateToMessage(channelID:location.channelID,postID:location.postID,threadID:location.threadID)
        return true
    }

    private func refreshChannels(checking destination: ChatNotificationDestination? = nil, interrupting: Bool = false) {
        guard let api = client else { return }
        // Keep a click's membership read alive during a burst of sidebar events.
        // Read again afterward for changes that arrived after that request started.
        if let lookup = sidebarNotificationLookup, lookup == notificationRouting.pending {
            if destination == nil { sidebarRefreshAfterLookup = true }
            if destination == nil || destination == lookup { return }
        }
        // Events that keep arriving must not end every read before it is answered. One that has not
        // started yet covers them too, and one more follows a read that is on its way.
        if destination == nil, !interrupting, sidebarNotificationLookup == nil, sidebarRefreshTask != nil {
            if sidebarReadStarted { sidebarRefreshAfterLookup = true }
            return
        }
        sidebarRefreshTask?.cancel()
        let expected = connectionGeneration
        let key = UUID()
        sidebarRefreshID = key; sidebarReadStarted = false
        if destination == nil { sidebarRefreshAfterLookup = false }
        if sidebarNotificationLookup != destination { sidebarNotificationLookup = destination }
        let pendingAtStart = notificationRouting.pending
        sidebarRefreshTask = Task { [weak self] in
            defer {
                if let self, self.sidebarRefreshID == key {
                    self.sidebarRefreshTask = nil; self.sidebarRefreshID = nil
                    if self.sidebarNotificationLookup != nil { self.sidebarNotificationLookup = nil }
                    if self.sidebarRefreshAfterLookup {
                        self.sidebarRefreshAfterLookup = false
                        self.refreshChannels()
                    }
                }
            }
            do {
                if destination == nil { try await Task.sleep(nanoseconds:150_000_000) }
                guard self?.sidebarRefreshID == key else { return }
                self?.sidebarReadStarted = true
                let requestedAt = Date(), known = Set(self?.channels.map(\.id) ?? [])
                let updated = try await api.channels()
                guard let self, self.connectionGeneration == expected, self.sidebarRefreshID == key, !Task.isCancelled else { return }
                self.failedSidebarRefreshes = 0
                if let destination, self.notificationRouting.pending != destination { return }
                guard updated.allSatisfy({ $0.id > 0 }), Set(updated.map(\.id)).count == updated.count else { throw ChatAPIError.invalidResponse }
                // A conversation created or joined after this read was sent can be missing from it. The next read knows it.
                guard self.channels.allSatisfy({ channel in known.contains(channel.id) || updated.contains { $0.id == channel.id } }) else {
                    self.sidebarRefreshAfterLookup = true
                    return
                }
                var botAccess: Bool?
                if let destination, let bot = updated.first(where: { $0.id == destination.channelID && $0.type == "chatbot" && $0.is_closed != true && $0.is_joined != false }) {
                    botAccess = try await self.checkNotificationBot(bot, for: destination, using: api)
                    guard self.connectionGeneration == expected, self.sidebarRefreshID == key, !Task.isCancelled,
                          self.notificationRouting.pending == destination else { return }
                }
                // The bot may have been subscribed again from another device.
                if updated.contains(where: { $0.type == "chatbot" && self.blockedBotIDs.contains($0.creator_id ?? 0) }) {
                    let blocked = try? await api.blockedChatbotIDs()
                    guard self.connectionGeneration == expected, self.sidebarRefreshID == key, !Task.isCancelled else { return }
                    if let blocked { self.blockedBotIDs = blocked }
                }
                let previous = self.channels
                self.channels = updated.filter { !self.knownClosedChannelIDs.contains($0.id) && $0.is_closed != true && $0.is_joined != false }.sorted { self.title($0).localizedCaseInsensitiveCompare(self.title($1)) == .orderedAscending }
                self.refreshSidebarMembership(previous: previous, api: api, session: expected)
                // Restored access arrives as a new saved key for the open conversation.
                if let open = self.selectedChannel, open.encrypted, self.canRead(open.id),
                   let old = previous.first(where: { $0.id == open.id }), old.channel_key_enc != open.channel_key_enc { self.loadSelection() }
                self.notifications.reviewRead(self.channels, requestedAt: requestedAt)
                // The person who closes a channel knows why it is gone.
                if let selected = self.selection, !self.channels.contains(where: { $0.id == selected }), self.pendingChannelClosures[selected] != nil || self.knownClosedChannelIDs.contains(selected) {
                    self.leaveSelectedConversation(toPrevious: true)
                } else if let selected = self.selection, !self.channels.contains(where: { $0.id == selected }) {
                    self.leaveSelectedConversation(byApp: true)
                    self.showNotice(.init(kind: .conversation, text: NativeLocalizedStrings.text("This conversation is no longer available.")))
                }
                self.leaveGloballyHiddenConversation()
                if let pendingAtStart, self.notificationRouting.pending == pendingAtStart {
                    self.routePendingNotification(usingFreshChannels:true, botAccess:botAccess)
                }
            } catch {
                guard let self, self.connectionGeneration == expected, self.sidebarRefreshID == key, !Task.isCancelled else { return }
                guard let destination else {
                    // Reconnecting ended the member reads, and only a finished refresh starts them again.
                    // Unread numbers also come only from here. Without live updates the next connection reads them.
                    guard self.sidebarRetryID == nil, self.liveStatus == .live || !self.changedMemberships.isEmpty, (error as? ChatAPIError)?.isExpiredSession != true, !self.memberReadRetryDelays.isEmpty else { return }
                    let delay = self.memberReadRetryDelays[min(self.failedSidebarRefreshes, self.memberReadRetryDelays.count - 1)]
                    self.failedSidebarRefreshes += 1
                    let retry = UUID()
                    self.sidebarRetryID = retry
                    self.eventTasks[retry] = Task { [weak self] in
                        defer { self?.eventTasks[retry] = nil; if self?.sidebarRetryID == retry { self?.sidebarRetryID = nil } }
                        do { try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) } catch { return }
                        guard let self, self.connectionGeneration == expected, self.failedSidebarRefreshes > 0, self.liveStatus == .live || !self.changedMemberships.isEmpty,
                              self.sidebarRefreshID == nil || self.sidebarNotificationLookup != nil else { return }
                        self.sidebarRetryID = nil
                        self.refreshChannels()
                    }
                    return
                }
                guard self.notificationRouting.pending == destination else { return }
                self.notificationLookupFailed = true
            }
        }
    }

    func handleLiveEvent(_ received: ChatLiveEvent) {
        let event = received.normalized
        memberAccess.receive(event, account: connectionGeneration)
        if event.name == "client.channel.typing_v2" {
            if let status = ChatTypingStatus(event), status.channelID == selection { typing.update(status) }
            return
        }
        if event.name == "client.user.delete", let removed = event.payload.integer ?? event.payload["user_id"]?.integer,
           connected, removed == currentUserID {
            endAccountAccess(NativeLocalizedStrings.text("You no longer have access to Synology Chat. Contact your administrator."))
            return
        }
        switch event.name {
        case "client.broadcast", "client.user.update", "client.user.create", "client.user.delete", "client.user.updatekey":
            scheduleProfileRefresh()
            // New keys come with new keys for each encrypted conversation.
            if event.name == "client.user.updatekey" { refreshChannels() }
            // The account's own update also reports a pause changed on another device.
            if event.name == "client.user.update", event.payload["user_id"]?.integer.map({ $0 == currentUserID }) ?? true {
                refreshSnooze()
                refreshNameFormat(after: event.payload)
            }
        case "client.user.status", "client.user.activate", "client.user.deactivate":
            // Many people can come online at once. One read shows them all.
            if presenceRefresh == nil {
                presenceRefresh = Task { [weak self] in
                    do { try await Task.sleep(nanoseconds: 3_000_000_000) } catch { return }
                    guard let self else { return }
                    self.presenceRefresh = nil
                    let names = self.names, mentions = self.mentionNames, people = self.profileMentionIDs
                    do { try await self.refreshUserProfiles() } catch { self.retryProfileRefresh(after: error) }
                    // Who is online does not change whom one can mention, and an open list would start again.
                    if names != self.names || mentions != self.mentionNames || people != self.profileMentionIDs { self.mentionDirectoryRevision = UUID() }
                }
            }
        case "client.channel.join", "client.channel.disjoin", "client.channel.update":
            if event.name == "client.channel.join" {
                // It was closed before and exists again. The list read after this event decides.
                if let id = event.channelID, pendingChannelClosures[id] == nil { knownClosedChannelIDs.remove(id) }
                if let person = event.payload["user_id"]?.integer ?? event.payload["user"]?["user_id"]?.integer, person > 0, usersByID[person] == nil { scheduleProfileRefresh() }
            }
            if let id = event.channelID {
                changedMemberships.insert(id)
                memberReadIDs[id] = nil
            } else {
                changedMemberships.formUnion(channels.map(\.id))
                memberReadIDs.removeAll()
            }
            if event.channelID == nil || event.channelID == selection { mentionDirectoryRevision = UUID() }
        default: break
        }
        if ["client.post.reminder.set","client.post.reminder.delete"].contains(event.name),connected { reminderRevision = UUID();return }
        if ["client.post.schedule.set","client.post.schedule.delete"].contains(event.name),connected { scheduleRevision = UUID();return }
        if event.name == "client.setting.update" {
            guard connected else { return }
            displaySettingsRevision = UUID()
            // Synology replaces the entire AdminSetting record on this event.
            messageEditPolicy = .init(enabled: event.payload["allow_edit_message"] == .bool(true),
                                      minutes: event.payload["allow_edit_message_time_within_min"]?.integer ?? 0)
            if case .bool(let hidden)? = event.payload["hide_post_url_preview"] { hidesLinkPreviews = hidden }
            else { hidesLinkPreviews = true }
            if case .bool(let enabled)? = event.payload["allow_read_status"] { allowsReadStatus = enabled }
            else { allowsReadStatus = false }
            let allowedGuests = serverPolicy.allowGuest
            serverPolicy = ChatServerPolicy(event.payload)
            if allowedGuests == true, serverPolicy.allowGuest == false,
               directory.first(where: { $0.user_id == currentUserID })?.human_type == "guest" { endGuestAccess() }
            return
        }
        if event.name == "client.bot.msg" {
            showBotFailure(event.payload)
            return
        }
        if ["client.post.delete_batch", "client.post.delete_search_list"].contains(event.name) {
            guard connected, case .array(let channels)? = event.payload["channel_id_list"] else { return }
            reloadAfterBulkDeletion(in: Set(channels.compactMap(\.integer)))
            refreshChannels()
            return
        }
        if event.name == "client.channel.close",connected,let channelID = event.channelID {
            // The person's own request is still waiting for its confirmation.
            invalidateClosedChannel(channelID, byApp: pendingChannelClosures[channelID] == nil)
            refreshChannels()
            return
        }
        if event.name == "client.channel.archive",connected,let channelID = event.channelID {
            // Old live rows may remain in a collection or an in-flight read. They
            // must not become actionable again after moving into read-only history.
            let cached = posts + replies + imageViewerPosts + [threadRoot,documentPreviewPost].compactMap { $0 }
            deletedPostIDs.formUnion(cached.filter { $0.channel_id == channelID }.map(\.id))
            // A reply being written can no longer be sent, so its text is offered instead.
            deletedPostIDs.formUnion(threadDraftChannelIDs.filter { $0.value == channelID }.keys)
            retireOtherRecordings { $0.channel_id == channelID }
            retireCurrentDownloads { $0.channel_id == channelID }
            forgetRecentPage(channelID)
            if selection == channelID {
                closeDocumentPreview();pendingLocation = nil
                threadEndedByItself = threadRoot != nil
                loadSelection()
            }
            refreshChannels()
            return
        }
        if event.name == "client.notification.create", let api = client {
            refreshChannels()
            notificationEventCount += 1
            deliveryLog.notice("Server notification event received; enabled=\(self.notificationsEnabled, privacy: .public)")
            notificationDiagnosticState = .serverEvents(notificationEventCount,enabled:notificationsEnabled)
            guard notificationsEnabled else { return }
            let expected = connectionGeneration
            let receivedAt = Date()
            let key = UUID()
            notificationTaskIDs.insert(key)
            eventTasks[key] = Task { [weak self] in
                defer { self?.eventTasks[key] = nil; self?.notificationTaskIDs.remove(key) }
                // Re-read privacy settings so a change made in another client takes effect.
                let preferences = try? await api.notificationPreferences()
                var clock = preferences?.hasSnoozeConfiguration == true ? try? await api.serverClock() : nil
                guard let self, expected == self.connectionGeneration, !Task.isCancelled else { return }
                // One failed reading does not change how far the two clocks are apart.
                clock = clock ?? self.snooze.lastClock
                if preferences?.hasSnoozeConfiguration == true && clock == nil {
                    self.deliveryLog.notice("Notification held: snooze clock unavailable")
                    self.notificationDiagnosticState = .snoozeClockUnavailable;return
                }
                let timeZone = self.directory.first(where:{ $0.user_id == self.currentUserID })?.profileTimeZone
                if let preferences, !self.notificationPreferencesBusy {
                    self.snooze.update(preferences, clock: clock ?? .init(offset: 0), timeZone: timeZone)
                }
                let channelID = event.payload["post"]?["channel_id"]?.integer
                if preferences == nil, self.snooze.pausesAlerts() {
                    self.notificationDiagnosticState = .filtered
                    self.deliveryLog.notice("Notification held: paused when the preferences were last read")
                    return
                }
                await self.readNotificationMembers(channelID: channelID, api: api, session: expected)
                // A reconnect ends that read, not the notification.
                guard expected == self.connectionGeneration else { return }
                var known = self.channels.first(where: { $0.id == channelID })
                if known == nil {
                    // The first message of a new conversation can arrive before the list that contains it.
                    known = await NativeNotificationImage.load { try await api.channels() }?.first { $0.id == channelID }
                    guard expected == self.connectionGeneration else { return }
                }
                let channel = known
                var shown = preferences
                // It could be encrypted, so its text is not shown.
                if channel == nil { shown?.notification_showmessage = false }
                let title = self.notificationTitle(channel, sender: event.payload["post"]?["creator_id"]?.integer)
                let personalReminderChannel = channel?.type == "synobot" && channel?.creator_id == self.currentUserID ? channelID : nil
                let reply = event.payload["post"]?["thread_id"]?.integer ?? 0
                let visible = self.visibleLocation(inThread: reply > 0 && reply != event.payload["post"]?["post_id"]?.integer)
                @MainActor func content(visible: (channelID: Int64, threadID: Int64?)?) -> ChatNotificationMessage? {
                    ChatNotificationMessage.make(event: event, preferences: shown,
                    currentUserID: self.currentUserID, visibleChannelID: visible?.channelID,
                    visibleThreadID: visible?.threadID, channelTitle: title.text,
                    contentIsEncrypted: channel?.encrypted ?? true,
                    now:clock?.date() ?? Date(),accountTimeZone:timeZone,personalReminderChannelID:personalReminderChannel,
                    sender: { self.notificationSender($0) }, titleNamesSender: { title.namesSender || self.notificationTitleNames($0.creator_id, in: channel) },
                    mentionNames: self.mentionNames, systemText: { self.notificationSystemText($0, preview: $1) })
                }
                if var message = content(visible: visible) {
                    message.allowsReply = message.postTime > 0 && channel.map { self.canRead($0) && self.readOnlyConversation($0) == nil } == true
                    message.encrypted = channel?.encrypted ?? true
                    var image: Data?
                    if message.showsImage {
                        image = await NativeNotificationImage.load { try await api.thumbnail(postID: message.postID) }
                        // A reconnect cancels the picture, not the notification.
                        guard expected == self.connectionGeneration else { return }
                        // The conversation may have been opened while the picture loaded.
                        if let seen = self.visibleLocation(inThread: message.threadID != nil), seen.channelID == message.channelID, seen.threadID == message.threadID { return }
                    }
                    guard !self.notifications.wasRead(message, channel: self.channels.first { $0.id == message.channelID }, receivedAt: receivedAt) else { return }
                    self.notificationDiagnosticState = .submitting
                    self.deliveryLog.notice("Notification policy accepted; preferencesAvailable=\(preferences != nil, privacy: .public)")
                    self.notifications.deliver(message, image: image)
                } else {
                    // On screen, but not noticed by somebody who listens from the message box.
                    if visible != nil, let seen = content(visible: nil) { self.notifications.announceVisible(seen) }
                    self.notificationDiagnosticState = .filtered
                    self.deliveryLog.notice("Notification policy filtered event; preferencesAvailable=\(preferences != nil, privacy: .public)")
                }
            }
            return
        }
        if event.name == "client.post.create" {
            incomingPostCount += 1
            deliveryLog.notice("Post event received; serverNotificationSeen=\(self.notificationEventCount > 0, privacy: .public)")
            if notificationEventCount == 0 {
                notificationDiagnosticState = .postsWithoutNotification(incomingPostCount)
            }
        }
        guard event.name.hasPrefix("client.post.") else {
            if event.name == "client.broadcast" || event.name.hasPrefix("client.channel.") { refreshChannels() }
            return
        }
        refreshChannels()
        guard let channelID = event.channelID, let postID = event.postID else { return }
        let threadID = event.payload["thread_id"]?.integer ?? event.payload["data"]?["thread_id"]?.integer
        if ["client.post.create", "client.post.update", "client.post.set"].contains(event.name) {
            if let threadID, threadID > 0 { latestReplyCache.invalidate(channel: channelID, root: threadID) }
            threadListChanges.send(.init(channelID: channelID, postID: postID, threadID: threadID, deleted: false))
            if event.name != "client.post.create" { searchMemory.noteChange(of: postID) }
        }
        if event.name == "client.post.delete" {
            pollRevision &+= 1
            let rootID = replies.first(where: { $0.id == postID })?.thread_id ?? threadID
            applyPostDeletion(postID: postID, channelID: channelID, rootID: rootID)
            return
        }
        let watchesPost = collectionWatchesChannel(channelID, postID: postID) || imageGalleryContainsSource(postID: postID, channelID: channelID)
            || isViewerReplyParent(postID, channelID: channelID)
            || downloadHistory.contains { record in
                guard record.channelID == channelID, record.postID == postID, !record.sourceRemoved,
                      case .current = downloadSources[record.id] else { return false }
                return true
            }
        guard channelID == selection || watchesPost && canRead(channelID), let api = client else { return }
        collectionChanges.send(.init(accountGeneration:connectionGeneration,channelID:channelID,postID:postID,state:.invalidated))
        let expected = generation, expectedAccount = connectionGeneration
        let key = UUID()
        let reader = nativeThreadViewportToken
        if (event.name == "client.post.create" || pendingThreadCreations[postID] != nil), let root = threadRoot, root.channel_id == channelID,
           threadID == nil || threadID == root.id {
            // A later update can supersede this exact read before the create returns.
            pendingThreadCreations[postID] = key
        }
        // A change to a new message that has not been read yet takes over its arrival too.
        let arrives = event.name == "client.post.create" || pendingArrivals[postID] != nil
        if arrives { pendingArrivals[postID] = key }
        canonicalReadKeys[postID] = key
        eventTasks[key] = Task { [weak self] in
            defer {
                self?.eventTasks[key] = nil
                if let self, self.pendingArrivals[postID] == key { self.pendingArrivals[postID] = nil }
                if let self, self.pendingThreadCreations[postID] == key {
                    self.pendingThreadCreations[postID] = nil
                }
            }
            do {
                let post = try await ChatReadReceiptRetry.reading(arrives ? ChatReadReceiptRetry.arrivalDelays : []) {
                    try await api.post(channelID: channelID, postID: postID, threadID: threadID)
                }
                guard let self, self.connectionGeneration == expectedAccount, self.canonicalReadKeys[postID] == key, !Task.isCancelled else { return }
                if self.generation == expected {
                    if self.nativeThreadViewportToken == reader, self.pendingThreadCreations[postID] == key,
                       let root = self.threadRoot, root.channel_id == channelID, self.selection == channelID,
                       post.channel_id == channelID, post.id == postID, post.isReply, post.thread_id == root.id,
                       self.canRead(channelID), !post.hasDeletedSource(in: self.deletedPostIDs),
                       !self.replies.contains(where: { $0.id == postID }),
                       !self.threadViewingContext || postID > (self.replies.last?.id ?? root.id) {
                        // Report the arrival before inserting the row changes the visible geometry.
                        self.threadReplyArrivals.send(postID)
                    }
                    self.applyCanonical(post,readKey:key,fromLiveEvent:true)
                }
                else if self.canRead(channelID) {
                    self.invalidateChangedDownloadSources(post)
                    self.updateGallerySource(post); self.updateDocumentSource(post)
                    if self.collectionWatchesChannel(channelID, postID: postID) {
                        self.collectionChanges.send(.init(accountGeneration:expectedAccount,channelID:channelID,postID:postID,state:.updated(post)))
                    }
                }
                if post.isReply, let root = post.thread_id { self.refreshThreadHeader(channelID: channelID, rootID: root) }
            } catch {
                guard let self, self.connectionGeneration == expectedAccount, self.generation == expected, self.canonicalReadKeys[postID] == key, !Task.isCancelled else { return }
                guard channelID == self.selection || self.collectionWatchesChannel(channelID, postID: postID) || self.imageGalleryContainsSource(postID: postID, channelID: channelID) else { return }
                if arrives { self.noteMissingArrival(postID, channelID: channelID, threadID: threadID) }
                self.error = "A message changed, but it could not be loaded. Refresh this conversation."
            }
        }
    }

    private var missingArrival: Int64?
    /// A message arrived but could not be read. Nothing after it is marked read until a refresh has filled the gap.
    private func noteMissingArrival(_ postID: Int64, channelID: Int64, threadID: Int64?) {
        guard channelID == selection, !deletedPostIDs.contains(postID) else { return }
        missingArrival = postID
        let owner = threadID.flatMap { $0 > 0 && $0 != postID ? $0 : nil }
        if let root = threadRoot, threadID == nil || owner == root.id, !threadViewingContext, !threadIncomplete,
           !replies.contains(where: { $0.id == postID }) {
            threadIncomplete = true; threadRefreshBoundary = replies.last { $0.id < postID }?.id
        }
        if owner == nil, !pageEndsEarly, !posts.contains(where: { $0.id == postID }) {
            refreshBoundary = refreshBoundary ?? posts.last { $0.id < postID }?.id
            refreshFailed = true
        }
    }

    private func refreshThreadHeader(channelID: Int64, rootID: Int64) {
        guard channelID == selection, canRead(channelID), let api = client else { return }
        let expected = generation
        let key = UUID()
        canonicalReadKeys[rootID] = key
        eventTasks[key] = Task { [weak self] in
            defer {
                self?.eventTasks[key] = nil
            }
            do {
                let root = try await api.post(channelID: channelID, postID: rootID)
                guard let self, self.generation == expected, self.canonicalReadKeys[rootID] == key, !Task.isCancelled else { return }
                self.applyCanonical(root, readKey: key)
            } catch { /* The message operation is already confirmed. Reopening the thread retries this read. */ }
        }
    }

    private func beginHistoryRead() -> UUID {
        let key = UUID()
        historyReadUpdates[key] = [:]
        return key
    }

    private func reconcileHistory(_ snapshot: [ChatPost], key: UUID, includeNew: Bool, includeReplyUpdates: Bool = true, retainingUpdateIDs:Set<Int64> = []) -> [ChatPost] {
        // Only later messages are new. A changed one above this page would hide the history in between.
        let ids = Set(snapshot.map(\.id)), first = ids.min()
        let updates = (historyReadUpdates[key] ?? [:]).values.filter { post in
            (includeReplyUpdates || !post.isReply) && (ids.contains(post.id) || retainingUpdateIDs.contains(post.id)
                || includeNew && first.map { post.id > $0 } != false)
        }
        return ChatTimeline.merge(snapshot, Array(updates), excluding: deletedPostIDs)
    }

    private func hasNewerMainUpdate(key: UUID, after boundary: Int64) -> Bool {
        historyReadUpdates[key]?.values.contains {
            !$0.isReply && $0.id > boundary && ($0.delete_at ?? 0) == 0 && !deletedPostIDs.contains($0.id)
        } == true
    }

    private func hasNewerReplyUpdate(key: UUID, root: ChatPost) -> Bool {
        guard let boundary = replies.last?.id ?? requestedThreadReplyID else { return false }
        return historyReadUpdates[key]?.values.contains {
            $0.channel_id == root.channel_id && $0.thread_id == root.id && $0.id > boundary
                && ($0.delete_at ?? 0) == 0 && !deletedPostIDs.contains($0.id)
        } == true
    }

    private func applyCanonical(_ post: ChatPost, readKey: UUID? = nil, fromLiveEvent: Bool = false, onlyUpdatingLoadedRows: Bool = false) {
        guard !deletedPostIDs.contains(post.id) else { return }
        // Keep the last read ticket after completion: an older write response can
        // arrive after the newer read has already published its canonical state.
        if let readKey { guard canonicalReadKeys[post.id] == readKey else { return } }
        else if canonicalReadKeys[post.id] != nil { return }
        if (post.delete_at ?? 0) > 0 {
            applyPostDeletion(postID: post.id, channelID: post.channel_id, rootID: post.thread_id)
            return
        }
        if !post.isDeletedPoll, post.type == "vote", readerPost(for: post)?.isDeletedPoll == true { return }
        guard canRead(post.channel_id) else { return }
        invalidateChangedDownloadSources(post)
        updateGallerySource(post)
        if fromLiveEvent || imageHistoryArrivals[post.id] != nil { receiveGalleryImage(post) }
        updateDocumentSource(post)
        collectionChanges.send(.init(accountGeneration:connectionGeneration,channelID:post.channel_id,postID:post.id,state:.updated(post)))
        guard post.channel_id == selection else { return }
        // Saving a search result updates its collection without importing an older
        // message or reply into the part of the conversation currently on screen.
        if onlyUpdatingLoadedRows {
            let window = post.isReply ? replies : posts
            guard window.contains(where: { $0.id == post.id }) else {
                if threadRoot?.id == post.id { threadRoot = post }
                return
            }
        }
        if post.type == "vote" { pollRevision &+= 1 }
        for key in Array(historyReadUpdates.keys) { historyReadUpdates[key]?[post.id] = post }
        // A new message alone would look like the whole conversation or thread, so what never loaded is read again.
        if fromLiveEvent, !post.isReply, refreshFailed, loadedHistoryContentScope == nil, !loadingHistory, !isEditingMessage {
            loadSelection(preservingThread: true)
            return
        }
        if post.isReply, threadRoot?.id == post.thread_id, threadIncomplete, !threadViewingContext, !loadingThread, replies.isEmpty,
           confirmedReplyPage != nativeThreadViewportToken {
            Task { await refreshOpenThreadPreservingReader() }
            return
        }
        // Lists, votes and live updates also reach messages above the loaded page. Adding one of those would hide
        // the history in between, because earlier messages are loaded from the first row.
        let isAbovePage = canLoadOlder && posts.first.map { post.id < $0.id } == true
        let isAboveReplies = canLoadOlderReplies && replies.first.map { post.id < $0.id } == true
        if !post.isReply, !isAbovePage, !pageEndsEarly || posts.contains(where: { $0.id == post.id }) {
            posts = ChatTimeline.merge(posts, [post])
        } else if !post.isReply, pageEndsEarly, let boundary = posts.last?.id, post.id > boundary {
            canLoadNewer = true
        }
        if threadRoot?.id == post.id { threadRoot = post }
        else if threadRoot?.id == post.thread_id, !threadViewingContext && !isAboveReplies || replies.contains(where: { $0.id == post.id }) {
            replies = ChatTimeline.merge(replies, [post])
        } else if threadViewingContext, let root = threadRoot, root.id == post.thread_id,
                  let boundary = replies.last?.id ?? requestedThreadReplyID, post.id > boundary, (post.delete_at ?? 0) == 0 {
            canLoadNewerReplies = true
        }
    }

    func dismissThread() {
        guard threadRoot != nil, !isEditingMessage else { return }
        discardPendingNavigation()
        closeThread()
    }

    /// Set when the open thread went away although nobody closed it. The keyboard must then not move to the
    /// conversation, where the rest of the reply would be read by everyone.
    var threadEndedByItself = false
    func closeThread(preservingAttachmentViewer: Bool = false) {
        requestedThreadReplyID = nil
        nativeThreadScrollPostID = nil
        if composerAttachmentContext?.rootID != nil { cancelComposerAttachmentPreparation() }
        if attachmentBatch?.rootID != nil { dismissAttachmentBatch() }
        if let root = threadRoot {
            for session in [documentSession].compactMap({ $0 }) + otherRecordings.values where session.post.isReply { rememberInlineRecording(session) }
            retireOtherRecordings { $0.isReply && $0.thread_id == root.id }
        }
        if !preservingAttachmentViewer {
            closeImageViewer()
            if !documentPreviewInlineAudio || documentPreviewPost?.isReply == true { closeDocumentPreview() }
        }
        visibleThreadTarget = nil
        threadReadState?.update(nil)
        earliestLoadedReplyID = nil
        threadGeneration += 1
        threadViewport = nil;threadRecoveryAnchor = nil;threadRefreshRequestID = nil;threadReadRevision = UUID()
        threadRoot = nil; replies = []
        threadIncomplete = false
        loadingThread = false; canLoadOlderReplies = false;canLoadNewerReplies = false; threadViewingContext = false
        if error == Self.threadOpeningFailure { error = nil }
    }
    private static let threadOpeningFailure = "Could not load this thread. Close it and try again."

    func latestReplyKey(for root: ChatPost) -> NativeLatestReplyKey? {
        guard root.channel_id == selection, !root.isReply, let count = root.comment_count, count > 0,
              canReadMessageActionSource(root) else { return nil }
        return .init(account: accountGeneration, encryption: encryptionGeneration, reader: historyViewportToken,
                     channel: root.channel_id, root: root.id, count: count, lastCommentAt: root.last_comment_at)
    }

    func latestReply(for root: ChatPost, key: NativeLatestReplyKey) async -> ChatLatestReply? {
        guard latestReplyKey(for: root) == key, let client else { return nil }
        let reply = await latestReplyCache.read(key) { try await client.latestReply(channelID: key.channel, rootID: key.root) }
        guard !Task.isCancelled, let reply, !deletedPostIDs.contains(reply.post_id),
              let current = posts.first(where: { $0.channel_id == key.channel && $0.id == key.root }),
              latestReplyKey(for: current) == key else { return nil }
        return reply
    }

    private func replyDay(_ date: Date, relativeTo now: Date) -> String? {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        if date > calendar.startOfDay(for: now), calendar.isDate(date, inSameDayAs: now) { return nil }
        if let start = calendar.dateInterval(of: .year, for: now)?.start, date > start {
            return date.formatted(.dateTime.locale(Locale(identifier: "en_US")).month(.abbreviated).day())
        }
        return formattedDate(date, dateOnly: true)
    }

    func latestReplyDescription(author: String, date: Date, now: Date = Date()) -> String {
        if let day = replyDay(date, relativeTo: now) {
            return NativeLocalizedStrings.objects("%@ replied on %@", author, day)
        }
        return NativeLocalizedStrings.objects("%@ replied at %@", author, formattedDate(date, timeOnly: true))
    }

    func threadPostTime(_ date: Date, now: Date = Date()) -> String {
        let time = formattedDate(date, timeOnly: true)
        guard let day = replyDay(date, relativeTo: now) else { return time }
        return NativeLocalizedStrings.objects("%@, %@", day, time)
    }

    func openThread(_ post: ChatPost, around replyID: Int64? = nil, preservingPendingNavigation: Bool = false) async {
        guard !isEditingMessage, (post.delete_at ?? 0) == 0, !deletedPostIDs.contains(post.id),
              let api = client, let channel = selectedChannel, post.channel_id == channel.id, channel.is_joined != false, canRead(channel.id) else { return }
        // The open thread can be replaced directly from the conversation beside it.
        if let threadRoot, threadRoot.id != post.id { closeThread() }
        else if threadRoot != nil, !preservingPendingNavigation { threadFocusRequests.send() }
        let keepingReplies = preservingPendingNavigation && threadRoot?.channel_id == post.channel_id && threadRoot?.id == post.id
        if !preservingPendingNavigation { discardPendingNavigation() }
        nativeThreadScrollPostID = nil
        requestedThreadReplyID = nil
        threadLookupFailure = nil
        if !keepingReplies {
            // Files being prepared for the conversation itself are not affected by the thread beside it.
            if composerAttachmentContext?.rootID != nil { cancelComposerAttachmentPreparation() }
            if attachmentBatch != nil { dismissAttachmentBatch() }
        }
        earliestLoadedReplyID = nil
        threadGeneration += 1
        threadViewport = nil;threadRecoveryAnchor = replyID;threadRefreshRequestID = nil;threadReadRevision = UUID()
        threadRoot = post
        if !keepingReplies { replies = [] }
        threadIncomplete = true; threadRefreshBoundary = nil
        canLoadOlderReplies = false
        canLoadNewerReplies = false
        threadViewingContext = replyID != nil
        await loadThreadOpeningPage(post,around:replyID,channel:channel,api:api)
    }

    private func hasLaterReply(than boundary: Int64, in root: ChatPost, using api: ChatAPIClient) async throws -> Bool {
        do {
            let page = try await api.threadWindow(channelID: root.channel_id, rootID: root.id,
                                                  postID: boundary, previous: 0, next: 1)
            return page.contains { $0.id > boundary }
        } catch where ChatReadReceiptRetry.isTransient(error) || ChatAPIError.meansMissingPost(error) {
            // The page itself succeeded. Leave its forward control available, which also gets past a deleted reply.
            return true
        }
    }

    private func threadHistoryReadIsCurrent(_ expected: Int, epoch: Int, encryptionEpoch: Int, channel: ChatChannel) -> Bool {
        !Task.isCancelled && selectedChannel?.is_joined != false
            && historyReadIsCurrent(expected, epoch: epoch, encryptionEpoch: encryptionEpoch, channel: channel)
    }

    private enum ThreadOpeningMode { case open, retryExact, returnToLatest }

    private func loadThreadOpeningPage(_ post: ChatPost, around replyID: Int64?, channel: ChatChannel, api: ChatAPIClient,
                                       mode: ThreadOpeningMode = .open) async {
        var expectedThread = threadGeneration
        let revision = threadReadRevision, expected = generation
        let retainingPage = mode == .retryExact
        loadingThread = true
        if error == Self.threadOpeningFailure { error = nil }
        let historyKey = beginHistoryRead()
        defer {
            historyReadUpdates[historyKey] = nil
            if generation == expected, threadGeneration == expectedThread,threadReadRevision == revision { loadingThread = false }
        }
        let epoch = connectionGeneration, encryptionEpoch = encryptionGeneration
        func isCurrent() -> Bool {
            threadHistoryReadIsCurrent(expected, epoch: epoch, encryptionEpoch: encryptionEpoch, channel: channel)
                && threadGeneration == expectedThread && threadReadRevision == revision && threadRoot?.id == post.id
        }
        do {
            let keptNeighbours = retainingPage && !replies.isEmpty
            var items: [ChatPost]
            var hasOlder = canLoadOlderReplies
            var hasNewer = canLoadNewerReplies
            if retainingPage {
                items = replies
            } else if let replyID {
                var neighbour: ChatPost?
                // Keep the requested reply at the end of its opening page. One
                // successor tells us whether the reader can continue forward.
                do {
                    let page = try await api.threadWindow(channelID: post.channel_id, rootID: post.id,
                                                          postID: replyID, previous: 30, next: 1)
                    guard isCurrent() else { return }
                    items = page.filter { $0.id <= replyID }
                    hasOlder = items.filter { $0.id < replyID }.count >= 30
                    hasNewer = page.contains { $0.id > replyID }
                    neighbour = page.first
                } catch where ChatAPIError.meansMissingPost(error) {
                    // Nothing can be read around a reply that is gone, so the newest ones are shown with its notice.
                    items = try await latestReplyPage(for: post, using: api)
                    guard isCurrent() else { return }
                    hasOlder = items.count >= 30
                    hasNewer = false
                }
                if items.isEmpty, let neighbour {
                    items = [neighbour]
                    hasNewer = try await hasLaterReply(than: neighbour.id, in: post, using: api)
                    guard isCurrent() else { return }
                }
            } else if mode == .returnToLatest {
                items = try await latestReplyPage(for: post, using: api)
                guard isCurrent(), !isEditingMessage, !preparingComposerAttachment, attachmentBatch == nil else { return }
                hasOlder = items.count >= 30
                // Commit the switch only after the new page is available. A failed read
                // leaves the selected reply, scroll position and outstanding hint intact.
                threadGeneration += 1
                expectedThread = threadGeneration
                threadViewport = nil
                threadRecoveryAnchor = nil
                earliestLoadedReplyID = nil
                nativeThreadScrollPostID = nil
                threadViewingContext = false
                canLoadNewerReplies = false
            } else {
                let page = try await api.threadPosts(channelID:post.channel_id,rootID:post.id)
                guard isCurrent() else { return }
                items = page.filter { $0.channel_id == post.channel_id && $0.thread_id == post.id && $0.id != post.id }
                hasOlder = items.count >= 30
            }
            var lookupFailure: ThreadLookupFailure?
            if let replyID, !deletedPostIDs.contains(replyID), !items.contains(where: { $0.id == replyID }) {
                // A page ending at a cursor can omit the cursor itself. Preserve the
                // surrounding replies if the exact lookup is empty or fails.
                do {
                    let exact = try await api.threadWindow(channelID: post.channel_id, rootID: post.id,
                                                           postID: replyID, previous: 0, next: 0)
                    guard isCurrent() else { return }
                    items.append(contentsOf: exact)
                } catch where ChatAPIError.meansMissingPost(error) {
                    guard isCurrent() else { return }
                } catch {
                    guard isCurrent() else { return }
                    lookupFailure = .exactReply
                }
            }
            replies = reconcileHistory(items, key: historyKey, includeNew: replyID == nil,
                                       retainingUpdateIDs: replyID.map { [$0] } ?? [])
                .filter { $0.channel_id == post.channel_id && $0.id != post.id && $0.thread_id == post.id }
            requestedThreadReplyID = replyID
            threadLookupFailure = lookupFailure
            if let replyID {
                // Keep the lookup identity for Retry and the notice. Position a missing
                // reply beside its closest preceding neighbour in this ordered window.
                nativeThreadScrollPostID = ChatHistoryWindow.scrollTarget(near: replyID, in: replies)
                if nativeThreadScrollPostID == replyID {
                    jumpHighlight = (channel.id, replyID, nativeThreadViewportToken, Date())
                }
            }
            if !retainingPage { confirmedReplyPage = nativeThreadViewportToken; threadIncomplete = false }
            earliestLoadedReplyID = [earliestLoadedReplyID, items.map(\.id).min(), replies.first?.id].compactMap { $0 }.min()
            canLoadOlderReplies = hasOlder && earliestLoadedReplyID != nil
            if replyID != nil {
                canLoadNewerReplies = (keptNeighbours ? canLoadNewerReplies : hasNewer)
                    || hasNewerReplyUpdate(key: historyKey, root: post)
                if !canLoadNewerReplies, threadContextIssue == nil, nativeThreadScrollPostID == replyID, replies.last?.id == replyID {
                    // The chosen reply is the newest one, so this is the latest page: it can be
                    // marked read and later replies join it, as when the thread opens normally.
                    threadViewingContext = false
                }
            }
        } catch {
            guard isCurrent() else { return }
            if mode == .returnToLatest {
                latestThreadPageFailed = true
                return
            }
            if !retainingPage { replies = [] }
            if let replyID, ChatReadReceiptRetry.isTransient(error) {
                requestedThreadReplyID = replyID
                threadLookupFailure = .openingPage
            } else {
                requestedThreadReplyID = nil
                threadLookupFailure = nil
                self.error = Self.threadOpeningFailure
            }
        }
    }

    private func latestReplyPage(for root: ChatPost, using api: ChatAPIClient) async throws -> [ChatPost] {
        let raw = try await api.threadPosts(channelID: root.channel_id, rootID: root.id)
        guard raw.count <= 31, Set(raw.map(\.id)).count == raw.count,
              raw.allSatisfy({ $0.id > 0 && $0.channel_id == root.channel_id &&
                  ($0.id == root.id ? !$0.isReply : $0.thread_id == root.id) }) else { throw ChatAPIError.invalidResponse }
        return ChatTimeline.merge([], raw.filter { $0.id != root.id })
    }

    /// Refresh only authoritative windows while retaining the same reader.
    /// A recent page cannot stand in for all the older replies already loaded.
    func refreshOpenThreadPreservingReader() async {
        guard let root = threadRoot,let channel = selectedChannel,root.channel_id == channel.id,channel.is_joined != false,
              canRead(channel.id),let api = client else { return }
        // A thread opened at one reply has no page to refresh until that opening succeeds.
        if threadViewingContext, replies.isEmpty, confirmedReplyPage != nativeThreadViewportToken,
           let target = requestedThreadReplyID ?? threadRecoveryAnchor {
            threadReadRevision = UUID(); threadRefreshRequestID = nil
            return await loadThreadOpeningPage(root, around: target, channel: channel, api: api)
        }
        let expected = generation,epoch = connectionGeneration,encryptionEpoch = encryptionGeneration,thread = threadGeneration
        let request = UUID(),historyKey = beginHistoryRead()
        let context = threadViewingContext
        let anchor = (context || threadViewport?.atBottom == false)
            ? threadViewport?.postID ?? threadRecoveryAnchor ?? replies.first?.id : nil
        let previousCanLoadOlder = canLoadOlderReplies, readerAtEnd = threadViewport?.atBottom == true
        let cachedLatest = threadIncomplete ? threadRefreshBoundary : replies.last?.id
        threadReadRevision = UUID();threadRefreshRequestID = request;loadingThread = true
        func isCurrent() -> Bool {
            threadHistoryReadIsCurrent(expected,epoch:epoch,encryptionEpoch:encryptionEpoch,channel:channel)
                && threadGeneration == thread && threadRoot?.id == root.id && threadRoot?.channel_id == channel.id
                && threadRefreshRequestID == request && threadViewingContext == context
        }
        defer {
            historyReadUpdates[historyKey] = nil
            if threadRefreshRequestID == request {
                threadRefreshRequestID = nil
                if generation == expected,threadGeneration == thread { loadingThread = false }
            }
        }
        do {
            var windows:[(posts:[ChatPost],latest:Bool,complete:Bool)] = []
            var mayHaveNewer = false, missed = false, showsNewest = false
            if let anchor {
                let (items, anchor) = try await readingPage(around: anchor, among: replies, while: isCurrent) {
                    try await api.threadWindow(channelID:channel.id,rootID:root.id,postID:$0,previous:15,next:15)
                }
                if context, items.filter({ $0.id > anchor }).count == 15, let last = items.last {
                    let boundary = max(last.id, cachedLatest ?? last.id)
                    mayHaveNewer = try await hasLaterReply(than: boundary, in: root, using: api)
                    guard isCurrent() else { return }
                }
                windows.append((items,false,false))
            }
            if !context || anchor == nil {
                var recent = try await latestReplyPage(for: root, using: api)
                guard isCurrent() else { return }
                var complete = recent.count < 30
                // More than thirty missed replies can leave a hole between
                // cached history and the new tail. Bridge that interval before
                // publishing it, rather than silently presenting a partial list.
                var bridgeReads = 0
                while !complete,let cachedLatest,let oldest = recent.first?.id,oldest > cachedLatest {
                    guard bridgeReads < 10 else { missed = true; break }
                    let page = try await api.threadWindow(channelID:channel.id,rootID:root.id,postID:oldest,previous:30,next:0)
                    guard isCurrent() else { return }
                    let earlier = page.filter { $0.id < oldest }
                    complete = earlier.count < 30
                    guard complete || !earlier.isEmpty else { throw ChatAPIError.invalidResponse }
                    recent = ChatTimeline.merge(recent,page)
                    bridgeReads += 1
                }
                // Replies between somebody reading further up and the newest page may have changed as well. Without an answer the known ones stay.
                // The same goes for replies on screen above the newest page.
                while !complete,bridgeReads < 5,let readerEnd = windows.first?.posts.last?.id ?? threadViewport?.postID,let oldest = recent.first?.id,oldest > readerEnd,
                      let page = try? await api.threadWindow(channelID:channel.id,rootID:root.id,postID:oldest,previous:30,next:0) {
                    guard isCurrent() else { return }
                    let earlier = page.filter { $0.id < oldest }
                    complete = earlier.count < 30 && page.contains { $0.id == oldest }
                    guard complete || !earlier.isEmpty else { break }
                    recent = ChatTimeline.merge(recent,page)
                    bridgeReads += 1
                }
                if missed,let cachedLatest,let first = recent.first?.id {
                    // Too much was missed to read it all here. Somebody in the newest replies stays there, anyone else at the
                    // known ones, and the rest loads from there. Open work keeps the thread as it is until the next refresh.
                    let visible = threadViewport?.postID ?? anchor ?? cachedLatest
                    showsNewest = visible >= first
                    guard showsNewest || visible <= cachedLatest,!isEditingMessage,imageViewerPost == nil,!documentPreviewIsPresented,
                          playingInlineAudioPostIDs.isDisjoint(with:replies.map(\.id)) else { throw ChatAPIError.invalidResponse }
                    if !showsNewest,windows.isEmpty {
                        let known = try await readingPage(around: cachedLatest, among: replies, while: isCurrent) {
                            try await api.threadWindow(channelID:channel.id,rootID:root.id,postID:$0,previous:15,next:15)
                        }
                        windows.append((known.page,false,false))
                    }
                }
                if !missed || showsNewest { windows.append((recent,true,complete)) }
            }
            guard isCurrent() else { return }
            let retainedIDs = Set(replies.map(\.id))
            var merged = replies
            for window in windows {
                if window.complete {
                    // A short latest page, or a bridged walk to the earliest
                    // reply, establishes the entire thread's remaining rows.
                    merged.removeAll()
                } else if let lower = window.posts.map(\.id).min(),let upper = window.posts.map(\.id).max() {
                    // A latest page also establishes that no cached reply newer
                    // than its newest row remains. An anchored page establishes
                    // only the closed interval it actually returned.
                    merged.removeAll { $0.id >= lower && (window.latest || $0.id <= upper) }
                } else if window.latest { merged.removeAll() }
                merged = ChatTimeline.merge(merged,window.posts,excluding:deletedPostIDs)
            }
            // Live replies after a gap load again with the missed ones.
            let leavesGap = missed && !showsNewest
            var hidesOwnReply = false
            if leavesGap,let last = (windows.compactMap { $0.posts.last?.id } + [cachedLatest ?? 0]).max() {
                hidesOwnReply = threadViewport?.atBottom == true && merged.contains { $0.id > last && $0.creator_id == currentUserID }
                merged.removeAll { $0.id > last }
            }
            // Older replies were not checked. At the end of the thread they are read again when somebody scrolls up.
            // What is on screen or still sounding stays, with everything after it.
            var dropped = false
            let endsHere = !context && anchor == nil && readerAtEnd && threadViewport?.atBottom == true && !isEditingMessage
                && imageViewerPost == nil && !documentPreviewIsPresented
            if missed ? showsNewest : endsHere,!windows.contains(where:{ $0.complete }),let checked = windows.compactMap({ $0.posts.first?.id }).min() {
                let first = min(checked,threadViewport?.postID ?? checked,playingInlineAudioPostIDs.intersection(merged.map(\.id)).min() ?? checked)
                if merged.contains(where:{ $0.id < first }) {
                    merged.removeAll { $0.id < first }
                    dropped = true;earliestLoadedReplyID = first
                }
            }
            let refreshed = reconcileHistory(merged,key:historyKey,includeNew:!context && !leavesGap,
                                             retainingUpdateIDs:dropped || leavesGap ? Set(merged.map(\.id)) : retainedIDs)
                .filter { $0.id != root.id && $0.channel_id == channel.id && $0.thread_id == root.id }
            // Older replies stay in the list unless a window covered them.
            keepEditorOfMissingMessage(among: refreshed, inThread: true) { _ in true }
            replies = refreshed
            if windows.contains(where: { $0.latest }) { confirmedReplyPage = nativeThreadViewportToken }
            if let complete = windows.last(where: { $0.complete }) {
                earliestLoadedReplyID = complete.posts.first?.id
                canLoadOlderReplies = false
            } else {
                let firstInWindows = windows.compactMap { $0.posts.first?.id }.min()
                earliestLoadedReplyID = [earliestLoadedReplyID, firstInWindows, replies.first?.id].compactMap { $0 }.min()
                canLoadOlderReplies = earliestLoadedReplyID != nil
                    && (previousCanLoadOlder || dropped || (cachedLatest == nil && windows.contains(where: { $0.latest })))
            }
            if context { canLoadNewerReplies = mayHaveNewer || hasNewerReplyUpdate(key: historyKey, root: root) }
            if leavesGap { requestedThreadReplyID = nil; threadViewingContext = true; canLoadNewerReplies = true }
            // Somebody who has just answered goes on at their reply, as after sending in older replies.
            if hidesOwnReply { replyAwaitsLatestPage = root.id }
            threadIncomplete = false
            if error == Self.threadOpeningFailure { error = nil }
            leaveThreadContextAtEnd()
        } catch is CancellationError { }
        catch {
            guard isCurrent() else { return }
            self.error = (error as? LocalizedError)?.errorDescription ?? NativeLocalizedStrings.text("Could not load this thread. Close it and try again.")
        }
    }

    func loadOlderReplies() async {
        guard !loadingThread, canLoadOlderReplies, let root = threadRoot, let channel = selectedChannel,
              root.channel_id == channel.id, channel.is_joined != false, canRead(channel.id), let api = client,
              var cursor = [earliestLoadedReplyID, replies.first?.id].compactMap({ $0 }).min() else { return }
        let expected = generation, epoch = connectionGeneration, encryptionEpoch = encryptionGeneration
        let thread = threadGeneration, revision = threadReadRevision
        let historyKey = beginHistoryRead()
        let failure = NativeLocalizedStrings.text("Could not load earlier replies. Try again.")
        loadingThread = true
        func isCurrent() -> Bool {
            threadHistoryReadIsCurrent(expected, epoch: epoch, encryptionEpoch: encryptionEpoch, channel: channel)
                && threadGeneration == thread && threadReadRevision == revision && threadRoot?.id == root.id
        }
        defer {
            historyReadUpdates[historyKey] = nil
            if generation == expected, threadGeneration == thread, threadReadRevision == revision { loadingThread = false }
        }
        do {
            while isCurrent() {
                let items: [ChatPost], edge = cursor
                (items, cursor) = try await readingPage(around: cursor, among: replies, while: isCurrent) {
                    try await api.threadWindow(channelID: channel.id, rootID: root.id, postID: $0, previous: 30, next: 0)
                }
                if cursor != edge { removeRows(replies, missingFrom: items) }
                let predecessors = items.filter { $0.id < cursor }
                let older = reconcileHistory(predecessors, key: historyKey, includeNew: false)
                let full = predecessors.count == 30
                if let first = predecessors.first {
                    cursor = first.id
                    earliestLoadedReplyID = cursor
                }
                if full && older.isEmpty { continue }
                replies = ChatTimeline.merge(replies, older, excluding: deletedPostIDs)
                canLoadOlderReplies = full
                if error == failure { error = nil }
                return
            }
        } catch is CancellationError { }
        catch {
            guard isCurrent() else { return }
            self.error = failure
        }
    }

    func loadNewerReplies() async {
        guard !loadingThread,threadViewingContext,canLoadNewerReplies,let root = threadRoot,
              let channel = selectedChannel,root.channel_id == channel.id,channel.is_joined != false,canRead(channel.id),
              let newest = replies.last?.id ?? requestedThreadReplyID,let api = client else { return }
        let expected = generation,epoch = connectionGeneration,encryptionEpoch = encryptionGeneration
        let thread = threadGeneration,revision = threadReadRevision
        let historyKey = beginHistoryRead()
        loadingThread = true
        func isCurrent()->Bool {
            threadHistoryReadIsCurrent(expected,epoch:epoch,encryptionEpoch:encryptionEpoch,channel:channel)
                && threadGeneration == thread && threadReadRevision == revision && threadRoot?.id == root.id && threadViewingContext
        }
        defer {
            historyReadUpdates[historyKey] = nil
            if generation == expected,threadGeneration == thread,threadReadRevision == revision { loadingThread = false }
        }
        do {
            var cursor = newest
            while true {
                let items: [ChatPost], edge = cursor
                (items, cursor) = try await readingPage(around: cursor, among: replies, while: isCurrent) {
                    try await api.threadWindow(channelID: channel.id, rootID: root.id, postID: $0, previous: 0, next: 30)
                }
                if cursor != edge { removeRows(replies, missingFrom: items) }
                let successors = items.filter { $0.id > cursor }
                var hasMore = false
                if successors.count == 30, let last = successors.last {
                    hasMore = try await hasLaterReply(than: last.id, in: root, using: api)
                    guard isCurrent() else { return }
                    cursor = last.id
                }
                let later = reconcileHistory(successors,key:historyKey,includeNew:false)
                if hasMore && later.isEmpty { continue }
                replies = ChatTimeline.merge(replies,later,excluding:deletedPostIDs)
                canLoadNewerReplies = hasMore || hasNewerReplyUpdate(key: historyKey, root: root)
                if let newerRepliesFailure, error == newerRepliesFailure { error = nil }
                newerRepliesFailure = nil
                leaveThreadContextAtEnd()
                break
            }
        } catch is CancellationError { }
        catch {
            guard isCurrent() else { return }
            newerRepliesFailure = (error as? LocalizedError)?.errorDescription ?? NativeLocalizedStrings.text("Could not load more messages.")
            self.error = newerRepliesFailure
        }
    }
    private var newerRepliesFailure: String?
    /// As in a conversation: once the last reply is loaded, the thread can be read to its end and later replies join it.
    private func leaveThreadContextAtEnd() {
        guard threadViewingContext, !canLoadNewerReplies, !replies.isEmpty, threadContextIssue == nil else { return }
        threadViewingContext = false
    }

    func sendReply() async {
        guard slashAllowsSubmission(replyDraft), slashCommandRequest == nil else { return }
        if canReply, startsCommand(replyDraft), let root = threadRoot {
            let epoch = accountGeneration
            do { if try await submitSlashCommand(inThread: true) { return } }
            catch is CancellationError { reportUncheckedText(channelID: root.channel_id, rootID: root.id, epoch: epoch); return }
            catch { if threadRoot?.id == root.id { self.error = error.localizedDescription } else { reportUncheckedText(channelID: root.channel_id, rootID: root.id, epoch: epoch) }; return }
            guard canReply, threadRoot?.id == root.id else { reportUncheckedText(channelID: root.channel_id, rootID: root.id, epoch: epoch); return }
        }
        guard canReply, let delivery = takeComposerText(inThread: true) else { return }
        await deliverPendingMessages(delivery)
    }

    func edit(_ post: ChatPost, text: String,owner:UUID? = nil,session:UUID? = nil) async -> Bool {
        guard post.file_props?.is_snippet != true,canEditOrDeleteMessage(post),let api = client,
              let channel = selectedChannel,post.channel_id == channel.id else { return false }
        let editor:MessageEditorScope?
        if let owner {
            guard activeMessageEditor == owner,let scope = messageEditorScope,scope.post == post.id,scope.channel == channel.id,
                  scope.account == accountGeneration,scope.encryption == encryptionGeneration,
                  scope.encrypted == channel.encrypted,scope.key == channel.channel_key_enc,
                  session == nil || scope.id == session else { return false }
            editor = scope
        } else {
            // Internal callers still get a preflight against their supplied
            // original post; they cannot bypass an active owned editor.
            guard activeMessageEditor == nil,session == nil else { return false }
            editor = nil
        }
        func reportEditError(_ message: String) {
            error = message
            messageEditErrorSession = editor?.id
        }
        if let warning = ChatMessageText.warning(for: text) { reportEditError(warning); return false }
        let baseline = editor?.baseline ?? ChatMessageEditBaseline(post)
        let threadID = editor?.thread ?? (post.isReply ? post.thread_id : nil)
        let expected = connectionGeneration,encryptionEpoch = encryptionGeneration
        /// Reading the result back needs no live updates.
        func current(live:Bool = true)->Bool {
            guard !Task.isCancelled,expected == connectionGeneration,!channel.encrypted || encryptionEpoch == encryptionGeneration,
                  selection == channel.id,live ? canInteract : connected,canRead(channel.id),currentUserID == post.creator_id,
                  !deletedPostIDs.contains(post.id),pendingMessageActions.contains(post.id),
                  channels.contains(where:{ $0.id == channel.id && $0.encrypted == channel.encrypted && $0.channel_key_enc == channel.channel_key_enc }) else { return false }
            if let owner,let editor { return activeMessageEditor == owner && messageEditorScope?.id == editor.id }
            return activeMessageEditor == nil
        }
        func handleConfirmedDeletion(_ fresh: ChatPost) -> Bool {
            guard (fresh.delete_at ?? 0) > 0, baseline.matchesIdentity(fresh) else { return false }
            messageIsGone()
            return true
        }
        func messageIsGone() {
            if editor != nil {
                messageEditorScope?.sourceDeleted = true
            } else {
                applyPostDeletion(postID: post.id, channelID: channel.id, rootID: threadID)
                reportEditError(NativeLocalizedStrings.text("This message was deleted."))
            }
        }
        pendingMessageActions.insert(post.id)
        error = nil
        defer { if expected == connectionGeneration { pendingMessageActions.remove(post.id) } }
        var dispatched = false
        var refusal: ChatAPIError?
        do {
            try Task.checkCancellation()
            let preflightKey = UUID();canonicalReadKeys[post.id] = preflightKey
            let fresh = try await api.post(channelID:channel.id,postID:post.id,threadID:threadID)
            guard current() else { throw ChatAPIError.connection }
            guard canonicalReadKeys[post.id] == preflightKey else {
                reportEditError(NativeLocalizedStrings.text("This message changed while it was being checked. Your draft is kept. Review it before saving again."))
                return false
            }
            if handleConfirmedDeletion(fresh) { return false }
            let sameMessage = baseline.matchesIdentity(fresh) && (fresh.delete_at ?? 0) <= 0
            if sameMessage,!baseline.matches(fresh) || editor?.sentText != nil,message(fresh,in:channel,reads:ChatMessageText.outgoing(text)) {
                // An earlier save whose answer was lost did arrive, or never did and the original text is wanted again.
                applyCanonical(fresh,readKey:preflightKey)
                return true
            }
            guard baseline.matches(fresh) || sameMessage && message(fresh,in:channel,reads:editor?.sentText) else {
                if sameMessage { applyCanonical(fresh,readKey:preflightKey) }
                reportEditError(NativeLocalizedStrings.text("This message changed since you started editing. Your draft is kept."))
                return false
            }
            let wire = try wireMessage(ChatMessageText.outgoing(text),channelID:channel.id)
            guard current() else { throw ChatAPIError.connection }
            guard messagePolicyAllowsChanges(to: fresh) else {
                reportEditError(timeToChangePassed(fresh) ? Self.changingTimePassed : NativeLocalizedStrings.text("This message can no longer be edited. Your draft is kept."))
                return false
            }
            if editor != nil { messageEditorScope?.sentText = ChatMessageText.outgoing(text) }
            // No documented server compare-and-set is available. This read
            // refuses detected conflicts but cannot eliminate a later race.
            do {
                try await Self.dispatching(&dispatched) { try await api.setPost(fresh,text:wire) }
            } catch let failure as ChatAPIError {
                // A missing acknowledgement may follow an applied write.
                // Confirm the exact wire text through the same read used on success.
                if dispatched { ChatLog.unconfirmed(failure) }
                guard dispatched,failure.mayHaveAppliedMutation else {
                    if failure.isDefiniteRefusal { refusal = failure }
                    throw failure
                }
            }
            guard current(live:false) else { throw ChatAPIError.connection }
            // A live update can supersede the confirmation read, even after
            // that read captured our text. Recheck once without repeating the write.
            for _ in 0..<2 {
                let readKey = UUID()
                canonicalReadKeys[post.id] = readKey
                let updated = try await api.post(channelID:channel.id,postID:post.id,threadID:threadID)
                guard current(live:false) else { throw ChatAPIError.connection }
                guard canonicalReadKeys[post.id] == readKey else { continue }
                if handleConfirmedDeletion(updated) { return false }
                guard baseline.matchesIdentity(updated),(updated.delete_at ?? 0) <= 0 else { throw ChatAPIError.invalidResponse }
                // A lagging read can echo our text from an older revision.
                let displayed = readerPost(for: updated) ?? fresh
                guard updated.revisionTime >= max(fresh.revisionTime, displayed.revisionTime) else { continue }
                applyCanonical(updated, readKey: readKey)
                guard updated.message.utf8.elementsEqual(wire.utf8) else { throw ChatAPIError.invalidResponse }
                return true
            }
            throw ChatAPIError.invalidResponse
        } catch {
            // This text was certainly not saved. An earlier one still may have been.
            if let editor,!dispatched || refusal != nil,messageEditorScope?.id == editor.id { messageEditorScope?.sentText = editor.sentText }
            // The connection can end while the change is on its way. The editor is still open and needs an answer.
            let editorIsOpen = editor.map { activeMessageEditor == owner && messageEditorScope?.id == $0.id } == true
                && expected == connectionGeneration && selection == channel.id && !deletedPostIDs.contains(post.id)
            guard current() || editorIsOpen else { return false }
            if ChatAPIError.meansMissingPost(error) { messageIsGone();return false }
            if let refusal { reportEditError(refusal.draftKeptMessage);return false }
            reportEditError(NativeLocalizedStrings.text(dispatched
                ? "The edit could not be confirmed. Your draft is kept. Check the message before saving again."
                : "Could not check the latest version of this message. Nothing was changed. Your draft is kept."))
            return false
        }
    }

    struct MessageDeletionReview: Identifiable {
        let id = UUID()
        let post: ChatPost
        let includesReplies: Bool
        fileprivate let account: Int
        fileprivate let encryption: Int
        fileprivate let reader: UUID
        fileprivate let inThread: Bool
        fileprivate let owner: UUID?
        fileprivate let session: UUID?
        fileprivate let baseline: ChatMessageEditBaseline
    }

    private func deletionIncludesReplies(_ post: ChatPost) -> Bool {
        !post.isReply && ((post.comment_count ?? 0) > 0 || (threadRoot?.id == post.id && !replies.isEmpty))
    }

    func reviewMessageDeletion(_ post: ChatPost, inThread: Bool) -> MessageDeletionReview? {
        guard selection == post.channel_id, canEditOrDeleteMessage(post) else { return nil }
        let editingTarget = messageEditorScope?.post == post.id
        let baseline = editingTarget ? messageEditorScope?.baseline : nil
        return MessageDeletionReview(post: post, includesReplies: deletionIncludesReplies(post),
            account: accountGeneration, encryption: encryptionGeneration,
            reader: inThread ? nativeThreadViewportToken : historyViewportToken, inThread: inThread,
            owner: activeMessageEditor, session: messageEditorScope?.id, baseline: baseline ?? ChatMessageEditBaseline(post))
    }

    private func deletionContextIsCurrent(_ review: MessageDeletionReview) -> Bool {
        let post = review.post
        return !Task.isCancelled && review.account == accountGeneration && review.encryption == encryptionGeneration
            && selection == post.channel_id && canInteract && canReadMessageActionSource(post)
            && currentUserID == post.creator_id
            && review.reader == (review.inThread ? nativeThreadViewportToken : historyViewportToken)
            && activeMessageEditor == review.owner && messageEditorScope?.id == review.session
    }

    /// Once confirmed, a deletion does not depend on the open conversation or on live updates.
    private func confirmedDeletionMayContinue(_ review: MessageDeletionReview) -> Bool {
        !Task.isCancelled && review.account == accountGeneration && review.encryption == encryptionGeneration
            && canReadMessageActionSource(review.post) && currentUserID == review.post.creator_id && deletionEditorIsUnchanged(review)
    }
    /// A new editor for the same message may hold text that the confirmation did not cover.
    private func deletionEditorIsUnchanged(_ review: MessageDeletionReview) -> Bool {
        messageEditorScope?.post != review.post.id || (activeMessageEditor == review.owner && messageEditorScope?.id == review.session)
    }

    func canConfirmMessageDeletion(_ review: MessageDeletionReview) -> Bool {
        deletionContextIsCurrent(review) && canEditOrDeleteMessage(review.post)
    }

    func delete(_ review: MessageDeletionReview, includingReplies: Bool) async {
        guard !review.includesReplies || includingReplies else { return }
        guard canConfirmMessageDeletion(review) else {
            // Something changed in the moment between the click and this call.
            if connected, review.account == accountGeneration, !deletedPostIDs.contains(review.post.id),
               !pendingMessageActions.contains(review.post.id), deletionEditorIsUnchanged(review) {
                reportOutcome(NativeLocalizedStrings.text("Could not check the message before deleting. Please try again."), in: review.post.channel_id, about: .deletion(review.post.id))
            }
            return
        }
        await delete(review.post, review: review)
    }

    func delete(_ post: ChatPost) async {
        await delete(post, review: nil)
    }

    private func delete(_ post: ChatPost, review: MessageDeletionReview?) async {
        guard canEditOrDeleteMessage(post), let api = client else { return }
        let expected = connectionGeneration
        pendingMessageActions.insert(post.id)
        error = nil
        defer { if expected == connectionGeneration { pendingMessageActions.remove(post.id) } }
        let ticket = UUID()
        let threadID = post.isReply ? post.thread_id : nil
        var dispatched = false
        do {
            if let review {
                guard confirmedDeletionMayContinue(review) else { throw ChatAPIError.connection }
                canonicalReadKeys[post.id] = ticket
                let latest = try await api.post(channelID: post.channel_id, postID: post.id, threadID: threadID)
                guard confirmedDeletionMayContinue(review) else { throw ChatAPIError.connection }
                guard messagePolicyAllowsChanges(to: post) else {
                    guard timeToChangePassed(post) else { throw ChatAPIError.connection }
                    reportOutcome(Self.changingTimePassed, in: post.channel_id, about: .deletion(post.id))
                    return
                }
                // Loading a conversation clears the keys. Only another key means a newer change.
                guard (canonicalReadKeys[post.id] ?? ticket) == ticket, review.baseline.matches(latest),
                      review.includesReplies || !deletionIncludesReplies(latest) else {
                    if review.baseline.matchesIdentity(latest) {
                        if (latest.delete_at ?? 0) > 0, messageEditorScope?.post == post.id, canonicalReadKeys[post.id] == ticket {
                            messageEditorScope?.sourceDeleted = true
                        } else { applyCanonical(latest, readKey: ticket) }
                    }
                    reportOutcome(NativeLocalizedStrings.text("The message or its replies changed. Review the conversation before deleting."), in: post.channel_id, about: .deletion(post.id))
                    return
                }
            }
            do {
                try await Self.dispatching(&dispatched) { try await api.deletePost(postID: post.id) }
            } catch let failure as ChatAPIError where dispatched && failure.mayHaveAppliedMutation {
                guard let review else { throw failure }
                guard expected == connectionGeneration, deletionEditorIsUnchanged(review) else { return }
                // The deletion can also arrive as a live update before its own answer is given up.
                if !deletedPostIDs.contains(post.id) {
                    let readKey = UUID()
                    canonicalReadKeys[post.id] = readKey
                    let latest = try await api.post(channelID: post.channel_id, postID: post.id, threadID: threadID)
                    guard expected == connectionGeneration, deletionEditorIsUnchanged(review) else { return }
                    guard (canonicalReadKeys[post.id] ?? readKey) == readKey || deletedPostIDs.contains(post.id),
                          review.baseline.matchesIdentity(latest) else { throw failure }
                    guard (latest.delete_at ?? 0) > 0 else { applyCanonical(latest, readKey: readKey); throw failure }
                }
            }
            guard expected == connectionGeneration else { return }
            if let review, let owner = review.owner, messageEditorScope?.post == post.id,
               messageEditorSession(owner: owner) == review.session {
                endMessageEditing(owner: owner)
            }
            applyPostDeletion(postID: post.id, channelID: post.channel_id, rootID: post.thread_id)
        } catch {
            guard expected == connectionGeneration, !deletedPostIDs.contains(post.id),
                  review.map(deletionEditorIsUnchanged) != false else { return }
            if ChatAPIError.meansMissingPost(error) {
                // It is gone already, which is what was asked for.
                if let review, let owner = review.owner, messageEditorScope?.post == post.id, messageEditorSession(owner: owner) == review.session {
                    endMessageEditing(owner: owner)
                }
                applyPostDeletion(postID: post.id, channelID: post.channel_id, rootID: post.thread_id)
                return
            }
            // After sending, a refused read says nothing about the deletion.
            reportOutcome(dispatched ? NativeLocalizedStrings.text("Deletion could not be confirmed. Refresh the conversation before trying again.")
                : Self.refusalMessage(error) ?? NativeLocalizedStrings.text("Could not check the message before deleting. Please try again."), in: post.channel_id, about: .deletion(post.id))
        }
    }

    private func applyPostDeletion(postID: Int64, channelID: Int64, rootID: Int64?) {
        pendingThreadCreations[postID] = nil
        canonicalReadKeys[postID] = UUID()
        if messageEditorScope?.channel == channelID, messageEditorScope?.post == postID {
            messageEditorScope?.sourceDeleted = true
        }
        deletedPostIDs.insert(postID)
        settleNotice(about: .deletion(postID))
        notifications.withdraw(postID: postID, channelID: channelID)
        if missingArrival == postID {
            // It could not be read because it was already gone.
            missingArrival = nil
            if channelID == selection, connected { loadSelection(preservingThread: true, preservingViewport: true) }
        }
        recordingProgress = recordingProgress.filter {
            $0.value.source.channelID != channelID || ($0.key != postID && $0.value.source.threadID != postID)
        }
        func affected(_ post: ChatPost) -> Bool {
            post.channel_id == channelID && (post.id == postID || post.thread_id == postID)
        }
        retireOtherRecordings(where: affected)
        retireCurrentDownloads(where: affected)
        if let displayed = imageViewerPost, affected(displayed) {
            closeImageViewer()
        } else {
            imageViewerPosts.removeAll(where: affected)
            imageViewerUpdates = imageViewerUpdates.filter { !affected($0.value) }
            imageHistoryArrivals = imageHistoryArrivals.filter { !affected($0.value) }
        }
        if let displayed = documentPreviewPost, affected(displayed) { closeDocumentPreview() }
        posts.removeAll { $0.id == postID }
        replies.removeAll { $0.id == postID }
        if threadRoot?.id == postID { closeUnavailableThread(postID) }
        latestReplyCache.invalidate(channel: channelID, root: rootID.flatMap { $0 > 0 ? $0 : nil } ?? postID)
        threadListChanges.send(.init(channelID: channelID, postID: postID, threadID: rootID, deleted: true))
        // Collection observers inspect the remaining gallery synchronously.
        collectionChanges.send(.init(accountGeneration: connectionGeneration, channelID: channelID, postID: postID, state: .deleted))
        if let rootID, rootID != 0, rootID != postID {
            refreshThreadHeader(channelID: channelID, rootID: rootID)
        }
    }

    /// A thread whose first message is gone cannot be opened any more, so a reply written for it is offered instead.
    /// The message can have been deleted while this app was closed.
    private func checkThreadsOfDrafts(in channel: ChatChannel, using api: ChatAPIClient) {
        let roots = threadDrafts.filter { root, text in
            threadDraftChannelIDs[root] == channel.id && text.contains { !$0.isWhitespace } && threadRoot?.id != root
                && !checkedDraftThreads.contains(root) && !deletedPostIDs.contains(root) && !posts.contains { $0.id == root }
        }.keys.sorted()
        guard !roots.isEmpty else { return }
        checkedDraftThreads.formUnion(roots)
        let epoch = connectionGeneration
        Task { [weak self] in
            for root in roots {
                do {
                    let post = try await api.exactContextPost(channelID: channel.id, postID: root, requiresRoot: true)
                    guard let self else { return }
                    guard epoch == self.connectionGeneration else { self.checkedDraftThreads.subtract(roots); return }
                    if post == nil || (post?.delete_at ?? 0) > 0 { self.applyPostDeletion(postID: root, channelID: channel.id, rootID: nil) }
                } catch { self?.checkedDraftThreads.remove(root) }
            }
        }
    }

    private func closeUnavailableThread(_ rootID: Int64) {
        if let editor = messageEditorScope, editor.post == rootID || editor.thread == rootID {
            recoverUnsavedEdit()
            activeMessageEditor = nil
            messageEditorScope = nil
        }
        // Someone who has just deleted the first message goes on in the conversation.
        threadEndedByItself = !pendingMessageActions.contains(rootID)
        closeThread()
        if let request = currentContextRequest, (request.location.thread ?? request.location.post) == rootID {
            contextRequest = (historyViewportToken, request.location, .unavailable)
        } else if !pendingMessageActions.contains(rootID) {
            // Someone who has just deleted it knows why it is gone.
            error = NativeLocalizedStrings.text("Message no longer available")
        }
    }

    func canManageSchedules(channelID:Int64) -> Bool {
        connected && selection == channelID && channels.first(where:{ $0.id == channelID })?.encrypted == false
    }
    var canCreateSchedule:Bool { canInteract && selectedConversationIsWritable && !scheduleBusy && scheduleCreationRecoveryError == nil && selectedChannel.map { canManageSchedules(channelID:$0.id) && pendingScheduledCreations[$0.id] == nil } == true }
    func scheduledMessages(channelID:Int64) async throws -> [ChatScheduledMessage] {
        guard canManageSchedules(channelID:channelID),let api = client else { throw ChatAPIError.connection }
        let expected = connectionGeneration
        if !scheduleBusy { restoreScheduledCreationRecovery(scope:scheduleCreationScope) }
        let reviewed = scheduledEditAttempts[channelID] ?? [:]
        let result = try await api.scheduledMessages(channelID:channelID)
        try checkConversationSession(expected)
        guard canManageSchedules(channelID:channelID) else { throw CancellationError() }
        if !scheduleBusy {
            for job in result {
                if let attempt = reviewed[job.id], job == attempt.requested {
                    discardScheduledEdit(attempt, channelID: channelID)
                }
            }
        }
        return result
    }
    private func resetScheduledCreationRecovery() {
        scheduleCreationJournal.deactivate();scheduleCreationScope = nil
        pendingScheduledCreations = [:];scheduleCreationRecoveryError = nil
    }
    private func restoreScheduledCreationRecovery(scope:String?) {
        scheduleCreationScope = scope
        guard let scope else {
            pendingScheduledCreations = [:]
            scheduleCreationRecoveryError = NativeLocalizedStrings.text("This account could not be identified for scheduled-send recovery. New schedules are disabled.")
            return
        }
        do {
            let records = try scheduleCreationJournal.activate(scope:scope)
            pendingScheduledCreations = Dictionary(uniqueKeysWithValues:records.map { ($0.channelID,$0) })
            scheduleCreationRecoveryError = nil
        } catch {
            scheduleCreationRecoveryError = NativeLocalizedStrings.text("Saved scheduled-send protection could not be loaded. New schedules are disabled. Keep the recovery file and refresh after resolving the storage problem.")
        }
    }
    func refreshScheduledCreationRecovery(channelID:Int64) throws {
        guard !scheduleBusy,canManageSchedules(channelID:channelID) else { throw ChatAPIError.connection }
        restoreScheduledCreationRecovery(scope:scheduleCreationScope)
        if let failure = scheduleCreationRecoveryError { throw ChatScheduleFailure(uncertain:true,message:failure) }
    }
    private func requireScheduledCreationRecovery(channelID:Int64) throws {
        if let failure = scheduleCreationRecoveryError { throw ChatScheduleFailure(uncertain:true,message:failure) }
        guard scheduleCreationScope != nil,scheduleCreationJournal.accountScope == scheduleCreationScope,
              pendingScheduledCreations[channelID] == nil else {
            throw ChatScheduleFailure(uncertain:true,message:NativeLocalizedStrings.text("A previous scheduled-send attempt needs review. Open Scheduled messages to check it before scheduling another message in this conversation."))
        }
    }
    private func scheduledCreationReview(_ record:ChatScheduledCreationIntent,jobs:[ChatScheduledMessage],generation:Int)->NativeScheduledCreationReview {
        .init(accountGeneration:generation,record:record,matchingJobs:record.candidates(in:jobs),acknowledgedJob:record.acknowledgedID.flatMap { id in jobs.first { $0.id == id } })
    }
    func reviewScheduledCreation(channelID:Int64) async throws -> NativeScheduledCreationReview {
        guard !scheduleBusy,canManageSchedules(channelID:channelID),let api = client else { throw ChatAPIError.connection }
        restoreScheduledCreationRecovery(scope:scheduleCreationScope)
        guard scheduleCreationRecoveryError == nil,let record = pendingScheduledCreations[channelID] else { throw ChatAPIError.invalidResponse }
        let lease = try scheduleCreationJournal.acquireActionLease(for:record);defer { lease.release() }
        restoreScheduledCreationRecovery(scope:scheduleCreationScope)
        guard scheduleCreationRecoveryError == nil,pendingScheduledCreations[channelID] == record else { throw ChatAPIError.invalidResponse }
        let expected = accountGeneration;scheduleBusy = true
        defer { if accountGeneration == expected { scheduleBusy = false } }
        let jobs = try await api.scheduledMessages(channelID:channelID)
        try checkConversationSession(expected)
        guard canManageSchedules(channelID:channelID) else { throw CancellationError() }
        return scheduledCreationReview(record,jobs:jobs,generation:expected)
    }
    /// Only a captured, explicitly reviewed outcome may release local protection.
    /// A missing job may already have delivered; this never infers safe retry.
    func clearReviewedScheduledCreation(_ reviewed:NativeScheduledCreationReview) async throws {
        let channel = reviewed.record.channelID
        guard !scheduleBusy,accountGeneration == reviewed.accountGeneration,canManageSchedules(channelID:channel),let api = client else { throw ChatAPIError.connection }
        restoreScheduledCreationRecovery(scope:scheduleCreationScope)
        guard scheduleCreationRecoveryError == nil,pendingScheduledCreations[channel] == reviewed.record else { throw ChatAPIError.invalidResponse }
        let lease = try scheduleCreationJournal.acquireActionLease(for:reviewed.record);defer { lease.release() }
        restoreScheduledCreationRecovery(scope:scheduleCreationScope)
        guard scheduleCreationRecoveryError == nil,pendingScheduledCreations[channel] == reviewed.record else { throw ChatAPIError.invalidResponse }
        let expected = accountGeneration;scheduleBusy = true
        defer { if accountGeneration == expected { scheduleBusy = false } }
        let jobs = try await api.scheduledMessages(channelID:channel)
        try checkConversationSession(expected)
        guard canManageSchedules(channelID:channel),scheduledCreationReview(reviewed.record,jobs:jobs,generation:expected) == reviewed else {
            throw ChatScheduleFailure(uncertain:true,message:NativeLocalizedStrings.text("The scheduled-send evidence changed. Review the latest result before clearing protection."))
        }
        do { try scheduleCreationJournal.remove(reviewed.record);pendingScheduledCreations[channel] = nil }
        catch {
            scheduleCreationRecoveryError = NativeLocalizedStrings.text("Scheduled-send protection could not be cleared. No server action was sent; refresh recovery state before trying again.")
            throw error
        }
    }
    @discardableResult func saveScheduledMessage(channelID:Int64,draft originalDraft:ChatScheduleDraft,editing:ChatScheduledMessage? = nil,entry:ChatScheduleEntry = .messageDraft,submittedAt:Date = Date()) async throws -> ChatScheduledMessage {
        _ = try originalDraft.validated(now: scheduleClock?.date(now: submittedAt) ?? submittedAt)
        guard canInteract,selectedConversationIsWritable,!scheduleBusy,canManageSchedules(channelID:channelID),let api = client else { throw ChatAPIError.connection }
        let expected = connectionGeneration
        var lease:ChatAccountActionLease?
        if editing == nil {
            restoreScheduledCreationRecovery(scope:scheduleCreationScope)
            try requireScheduledCreationRecovery(channelID:channelID)
            lease = try scheduleCreationJournal.acquireActionLease(keys:["create:\(channelID)"])
            restoreScheduledCreationRecovery(scope:scheduleCreationScope)
            try requireScheduledCreationRecovery(channelID:channelID)
        }
        defer { lease?.release() }
        let originalScope = scheduleCreationJournal.accountScope
        scheduleBusy = true
        defer { if expected == connectionGeneration { scheduleBusy = false } }
        var dispatched = false
        var receipt:ChatScheduledCreationIntent?
        var editAttempt: ChatScheduledEditAttempt?
        do {
            let clock = originalDraft.delay == nil ? (scheduleClock ?? ChatServerClock(offset: 0)) : try await api.serverClock()
            try checkConversationSession(expected)
            guard canInteract, selectedConversationIsWritable, canManageSchedules(channelID: channelID) else { throw CancellationError() }
            if originalDraft.delay != nil { scheduleClock = clock }
            let draft = try originalDraft.validated(now: clock.date(now: submittedAt))
            let before = try await api.scheduledMessages(channelID:channelID)
            try checkConversationSession(expected)
            if let editing {
                guard before.first(where:{ $0.id == editing.id }) == editing,editing.date > clock.date() else { throw ChatScheduleFailure(uncertain:false,message:NativeLocalizedStrings.text("This scheduled message changed or has already sent. Refresh the list before editing it.")) }
            }
            guard canInteract,selectedConversationIsWritable,canManageSchedules(channelID:channelID) else { throw CancellationError() }
            _ = try draft.validated(now: clock.date())
            if editing == nil {
                let record = try ChatScheduledCreationIntent(channelID:channelID,message:draft.message,sendAt:Int64(draft.milliseconds),before:before)
                do { try scheduleCreationJournal.remember(record) }
                catch {
                    restoreScheduledCreationRecovery(scope:originalScope)
                    throw ChatScheduleFailure(uncertain:false,message:NativeLocalizedStrings.text("The schedule was not sent because its recovery record could not be saved. Refresh Scheduled messages before trying again."))
                }
                receipt = record;pendingScheduledCreations[channelID] = record
                try checkConversationSession(expected)
                guard canInteract,canManageSchedules(channelID:channelID) else { throw CancellationError() }
            }
            let id:Int64
            if let editing {
                id = editing.id
                let requested = ChatScheduledMessage(cronjob_id: id, message: draft.message, send_at: draft.milliseconds)
                var reviewedDraft = originalDraft
                if reviewedDraft.delay != nil {
                    reviewedDraft.delay = nil
                    reviewedDraft.date = draft.date
                }
                let attempt = ChatScheduledEditAttempt(original: editing, draft: reviewedDraft, requested: requested)
                scheduledEditAttempts[channelID, default: [:]][id] = attempt
                editAttempt = attempt
                do { try await Self.dispatching(&dispatched) { try await api.setScheduledMessage(id: id, draft: draft, now: clock.date()) } }
                catch ChatAPIError.connection where dispatched {
                    // The job ID is known. A fresh list can confirm the change without sending it again.
                }
            } else {
                id = try await Self.dispatching(&dispatched) { try await api.createScheduledMessage(channelID:channelID,draft:draft,now:clock.date()) }
                if let record = receipt {
                    let known = try record.acknowledging(id)
                    // A late acknowledgement is checkpointed in its original account.
                    do {
                        try scheduleCreationJournal.replaceInScope(record,with:known,originalScope:originalScope)
                        receipt = known
                        if expected == connectionGeneration { pendingScheduledCreations[channelID] = known }
                    } catch {
                        if expected == connectionGeneration { scheduleCreationRecoveryError = NativeLocalizedStrings.text("The server returned a scheduled-send ID, but its recovery checkpoint could not be saved. Check Scheduled messages before making another schedule.") }
                    }
                }
            }
            try checkConversationSession(expected)
            let requested = ChatScheduledMessage(cronjob_id: id, message: draft.message, send_at: draft.milliseconds)
            let confirmed = try await ChatConfirmation.settled(after:dispatched) {
                let after = try await scheduledMessages(channelID: channelID)
                try checkConversationSession(expected)
                guard canManageSchedules(channelID:channelID),let confirmed = after.first(where: { $0 == requested }),
                      editing != nil || !before.contains(where:{ $0.id == id }) else { throw ChatAPIError.invalidResponse }
                return confirmed
            }
            if let editAttempt {
                discardScheduledEdit(editAttempt, channelID: channelID)
            } else {
                if retainedScheduleDraft(channelID:channelID,entry:entry) == originalDraft {
                    retainScheduleDraft(nil,channelID:channelID,entry:entry)
                }
                if entry == .messageDraft, let source = draft.sourceComposerText,
                   drafts[channelID]?.utf8.elementsEqual(source.utf8) == true {
                    drafts[channelID] = nil
                }
                if let receipt {
                    do {
                        try scheduleCreationJournal.remove(receipt)
                        pendingScheduledCreations[channelID] = nil;scheduleCreationRecoveryError = nil
                    } catch {
                        // Canonical success must remain success even if local cleanup fails.
                        scheduleCreationRecoveryError = NativeLocalizedStrings.text("The message is scheduled, but its local protection could not be cleared. Review this outcome before scheduling another message.")
                    }
                }
            }
            return confirmed
        } catch {
            if dispatched { ChatLog.unconfirmed(error) }
            if !dispatched,let editAttempt { discardScheduledEdit(editAttempt,channelID:channelID) }
            if !dispatched,let receipt {
                do {
                    try scheduleCreationJournal.removeUndispatched(receipt,originalScope:originalScope)
                    if expected == connectionGeneration,pendingScheduledCreations[channelID] == receipt { pendingScheduledCreations[channelID] = nil }
                } catch { if expected == connectionGeneration { scheduleCreationRecoveryError = NativeLocalizedStrings.text("The unsent schedule's local protection could not be cleared. Refresh recovery state before trying again.") } }
            }
            guard expected == connectionGeneration else { throw CancellationError() }
            if dispatched { throw ChatScheduleFailure(uncertain:true,message:NativeLocalizedStrings.text("The scheduled-send change could not be confirmed. Your draft is kept. Review the previous attempt in Scheduled messages before trying again.")) }
            throw error
        }
    }
    func openScheduledMessageLink(_ destination: URL, job: ChatScheduledMessage, channelID: Int64, account: Int,
                                  open: (URL) -> Bool = { NSWorkspace.shared.open($0) }) async throws {
        try checkConversationSession(account)
        guard canManageSchedules(channelID: channelID),
              ChatMessageLinks.messageURL(destination.absoluteString) == destination,
              ChatMessageLinks.renderedDestinations(job.message).contains(destination) else { throw ChatAPIError.invalidResponse }
        let pending = try await scheduledMessages(channelID: channelID)
        try checkConversationSession(account)
        guard canManageSchedules(channelID: channelID) else { throw CancellationError() }
        guard pending.contains(job) else {
            throw ChatTransferError(interfaceKey: "This link changed or is no longer available. Refresh the message before opening it.")
        }
        guard open(destination) else {
            throw ChatMessageLinkPresentation.isLINE(destination)
                ? ChatTransferError(interfaceKey: "LINE could not be opened. Check that LINE is installed and try again.")
                : ChatTransferError(interfaceKey: "The website could not be opened. Check your default browser and try again.")
        }
    }

    func cancelScheduledMessage(_ job:ChatScheduledMessage,channelID:Int64) async throws -> ChatScheduleCancellationOutcome {
        guard canInteract,!scheduleBusy,canManageSchedules(channelID:channelID),let api = client else { throw ChatAPIError.connection }
        let expected = connectionGeneration
        scheduleBusy = true
        defer { if expected == connectionGeneration { scheduleBusy = false } }
        func checkContext() throws {
            try checkConversationSession(expected)
            guard canManageSchedules(channelID: channelID) else { throw CancellationError() }
        }

        let before = try await api.scheduledMessages(channelID: channelID)
        try checkContext()
        guard before.first(where: { $0.id == job.id }) == job, job.date > scheduleNow else {
            throw ChatScheduleFailure(uncertain: false, message: NativeLocalizedStrings.text("This message changed or is no longer pending. Refresh scheduled messages."))
        }
        guard canInteract else { throw ChatScheduleFailure(uncertain: false, message: Self.interruptedRequest) }

        let acknowledged: Bool
        do {
            try await api.cancelScheduledMessage(id: job.id)
            acknowledged = true
        } catch let failure as ChatAPIError where failure.mayHaveAppliedMutation {
            acknowledged = false
        } catch {
            try checkContext()
            throw error
        }
        try checkContext()
        do {
            let after = try await api.scheduledMessages(channelID: channelID)
            try checkContext()
            guard !after.contains(where: { $0.id == job.id }) else { throw ChatAPIError.invalidResponse }
        } catch {
            try checkContext()
            throw ChatScheduleFailure(uncertain: true, message: NativeLocalizedStrings.text("Cancellation could not be confirmed. Refresh scheduled messages before trying again."))
        }
        if acknowledged { return .cancelled }

        // A missing job is also consistent with delivery. Sample NAS time after the list read.
        let clock: ChatServerClock
        do { clock = try await api.serverClock() }
        catch {
            try checkContext()
            return .absentWithoutServerTime
        }
        try checkContext()
        return clock.date() < job.date ? .cancelled : .absentAfterDeadline
    }

    func canPin(_ post:ChatPost) -> Bool {
        canChange(post) && !pinStateNeedsRefresh.contains(post.id) && !post.isReply && canBrowsePinsAndFiles(post.channel_id)
    }
    func canForward(_ post:ChatPost) -> Bool {
        canChange(post) && post.channel_id == selection && currentUserID != nil
            && ChatForwardPolicy.supports(post,channel:channels.first(where:{ $0.id == post.channel_id }),users:directory)
    }
    /// Resolve new people without navigating away from the reviewed source.
    /// Initiation uses the shared durable receipt; forwarding remains a separate,
    /// single dispatch after every destination and the source have been rechecked.
    func forwardMessage(_ source:ChatPost,to entryIDs:Set<String>,reviewed:ChatQuickSwitchSnapshot) async throws -> [ChatPost] {
        guard !isEditingMessage else { throw NativeForwardFailure(uncertain:false,message:NativeLocalizedStrings.text("Finish editing your message before forwarding another one.")) }
        guard !sending else { throw NativeForwardFailure(uncertain:false,message:NativeLocalizedStrings.text("Another message is still being sent. Try again in a moment.")) }
        guard canForward(source),!channelManagementBusy,!quickSwitcherBusy,
              reviewed.accountGeneration == accountGeneration,reviewed.ownerID == currentUserID,
              !entryIDs.isEmpty,entryIDs.count <= 20,let api = client else { throw ChatAPIError.invalidResponse }
        try refreshForwardRecovery(expectedGeneration:accountGeneration)
        try requireForwardReviewCleared(sourceID:source.id,channelID:source.channel_id)
        let originals = reviewed.entries.filter { entryIDs.contains($0.id) }
        guard originals.count == entryIDs.count,originals.allSatisfy(ChatForwardPolicy.destination) else { throw ChatAPIError.invalidResponse }
        let epoch = accountGeneration,origin = selection,root = threadRoot?.id
        channelManagementBusy = true
        defer { if epoch == accountGeneration { channelManagementBusy = false } }
        var fresh = try await quickSwitchSnapshot(checking: .init(channelIDs: Set(originals.compactMap { $0.channel?.id }),
            people: Set(originals.filter { $0.channel == nil }.compactMap { $0.person.map { [reviewed.ownerID, $0.user_id] } })))
        func checkSourceContext() throws {
            try checkConversationSession(epoch)
            guard canInteract,origin == selection,root == threadRoot?.id,canForward(source),!isEditingMessage else { throw CancellationError() }
        }
        try checkSourceContext()
        // Validate the whole selection before the first possible initiation.
        for original in originals {
            if original.channel != nil {
                guard let current = fresh.entries.first(where:{ $0.id == original.id }),ChatForwardPolicy.sameDestination(original,current) else {
                    throw NativeForwardFailure(uncertain:false,message:NativeLocalizedStrings.text("A destination changed or is no longer available. Refresh destinations and review the selection."))
                }
            } else {
                guard let person = original.person else { throw ChatAPIError.invalidResponse }
                let existing = try existingConversation(members:[reviewed.ownerID,person.user_id],snapshot:fresh)
                guard fresh.canStartConversations || existing != nil else { throw ChatAPIError.invalidResponse }
                try validateConversationPeople([reviewed.ownerID,person.user_id],reviewed:reviewed,fresh:fresh)
            }
        }
        let currentSource = try await api.post(channelID:source.channel_id,postID:source.id,threadID:source.isReply ? source.thread_id : nil)
        try checkSourceContext()
        guard ChatForwardPolicy.sameContent(source,currentSource),ChatForwardPolicy.supports(currentSource,channel:fresh.channels.first(where:{ $0.id == source.channel_id }),users:fresh.users) else {
            throw NativeForwardFailure(uncertain:false,message:NativeLocalizedStrings.text("The source message changed. Reopen forwarding to review it."))
        }
        var resolved:[ChatQuickSwitchEntry] = []
        do {
            for original in originals {
                try checkSourceContext()
                if original.channel != nil { resolved.append(original);continue }
                guard let person = original.person else { throw ChatAPIError.invalidResponse }
                let result = try await resolveConversationStart(members:[reviewed.ownerID,person.user_id],reviewed:reviewed,fresh:fresh,
                    expectedExisting:nil,epoch:epoch,origin:origin,root:root)
                fresh = result.snapshot;resolved.append(result.entry)
            }
            // Other starts and external changes may have occurred during the loop.
            fresh = try await quickSwitchSnapshot(checking: .init(channelIDs: Set(resolved.compactMap { $0.channel?.id })));try checkSourceContext()
            for original in resolved {
                guard let current = fresh.entries.first(where:{ $0.id == original.id }),ChatForwardPolicy.sameDestination(original,current) else {
                    throw ChatTransferError(interfaceKey:"A forwarding destination changed. Refresh and review it again.")
                }
            }
        } catch {
            try checkConversationSession(epoch)
            if error is CancellationError { throw error }
            throw NativeForwardFailure(uncertain:false,message:NativeLocalizedStrings.object("No message was forwarded. A new conversation may have been created. %@",error.localizedDescription))
        }
        let targets = resolved.compactMap { $0.channel?.id }
        guard targets.count == entryIDs.count,Set(targets).count == targets.count else { throw ChatAPIError.invalidResponse }
        // Publish only current directory/channel metadata; selection, presence,
        // read state and main/thread drafts stay with the original conversation.
        directory = fresh.users;channels = fresh.channels
        for entry in resolved {
            if let id = entry.channel?.id { channelNames[id] = entry.title;setMemberIDs(entry.memberIDs.sorted(), channelID: id) }
        }
        let members = Dictionary(uniqueKeysWithValues:resolved.filter { $0.channel?.type == "anonymous" || $0.channel?.type == "synobot" }.compactMap { entry in entry.channel.map { ($0.id,entry.memberIDs) } })
        return try await forwardMessage(source,to:targets,reviewedMembers:members)
    }
    func forwardMessage(_ source:ChatPost,to targets:[Int64],reviewedMembers:[Int64:Set<Int64>] = [:]) async throws -> [ChatPost] {
        guard canForward(source),let api = client,let me = currentUserID,!targets.isEmpty,targets.count <= 20,
              Set(targets).count == targets.count,targets.allSatisfy({ id in channels.contains { $0.id == id && ChatForwardPolicy.destination($0) } }) else {
            throw NativeForwardFailure(uncertain:false,message:NativeLocalizedStrings.text("Choose available unencrypted conversations and a readable message."))
        }
        try refreshForwardRecovery(expectedGeneration:accountGeneration)
        try requireForwardReviewCleared(sourceID:source.id,channelID:source.channel_id)
        let expected = connectionGeneration
        pendingMessageActions.insert(source.id)
        defer { if expected == connectionGeneration { pendingMessageActions.remove(source.id) } }
        var dispatched = false
        var saved:ChatForwardIntent?
        let receiptScope = forwardJournal.accountScope
        do {
            let available = try await api.channels();try checkConversationSession(expected)
            guard targets.allSatisfy({ id in available.contains { $0.id == id && ChatForwardPolicy.destination($0) } }),
                  available.contains(where:{ $0.id == source.channel_id && ChatForwardPolicy.source($0) }) else {
                throw NativeForwardFailure(uncertain:false,message:NativeLocalizedStrings.text("A conversation is no longer available for forwarding. Refresh destinations."))
            }
            var previous:[Int64:Set<Int64>] = [:]
            var newestAt:[Int64:Double] = [:]
            for id in targets {
                let page = try await api.posts(channelID:id)
                try checkConversationSession(expected)
                guard page.allSatisfy({ $0.create_at.isFinite && $0.create_at >= 0 && $0.create_at < 253402300800000 }) else { throw ChatAPIError.invalidResponse }
                previous[id] = Set(page.map(\.id));newestAt[id] = page.map(\.create_at).max() ?? 0
                if let wanted = reviewedMembers[id] {
                    let ids = try await api.members(channelID:id);try checkConversationSession(expected)
                    guard Set(ids) == wanted,ids.count == wanted.count else {
                        throw NativeForwardFailure(uncertain:false,message:NativeLocalizedStrings.text("The people in a destination changed. Refresh and review it before forwarding."))
                    }
                }
            }
            let current = try await api.post(channelID:source.channel_id,postID:source.id,threadID:source.isReply ? source.thread_id : nil)
            try checkConversationSession(expected)
            guard selection == source.channel_id,ChatForwardPolicy.supports(current,channel:channels.first(where:{ $0.id == current.channel_id }),users:directory),
                  ChatForwardPolicy.sameContent(source,current) else {
                throw NativeForwardFailure(uncertain:false,message:NativeLocalizedStrings.text("The source message changed. Reopen forwarding to review it."))
            }
            guard canInteract,selection == source.channel_id,targets.allSatisfy({ id in channels.contains { $0.id == id && ChatForwardPolicy.destination($0) } }) else { throw CancellationError() }
            let receipt = try ChatForwardIntent(source:current,targets:targets,previous:previous,newestAt:newestAt)
            do { try forwardJournal.remember(receipt) }
            catch { forwardRecoveryError = NativeLocalizedStrings.text("The forward was not sent because its recovery record could not be saved. Repair storage and refresh saved state.");throw error }
            saved = receipt;pendingForwards[receipt.id] = receipt
            try checkConversationSession(expected)
            do { try await Self.dispatching(&dispatched) { try await api.forwardPost(postID:source.id,channelIDs:targets) } }
            catch let refusal as ChatAPIError where refusal.isDefiniteRefusal && targets.count > 1 {
                // With several destinations, some may already have received it.
                dispatched = true;throw refusal
            }
            try checkConversationSession(expected)
            let sent = receipt
            var confirmed:[ChatPost] = []
            for id in targets {
                confirmed.append(try await ChatConfirmation.settled(after:dispatched) {
                    let page = try await api.posts(channelID:id)
                    try checkConversationSession(expected)
                    let matches = page.filter { sent.newerThanBaseline($0) && ChatForwardPolicy.receipt($0,source:current,channelID:id,userID:me,previous:previous[id] ?? []) }
                    guard matches.count == 1 else { throw ChatAPIError.invalidResponse }
                    return matches[0]
                })
            }
            if selection == source.channel_id,!pageEndsEarly {
                posts = ChatTimeline.merge(posts,confirmed.filter { $0.channel_id == selection })
            }
            if let saved {
                do { try forwardJournal.remove(saved);pendingForwards.removeValue(forKey:saved.id) }
                catch { forwardRecoveryError = NativeLocalizedStrings.text("Forwarding was confirmed, but its saved record could not be cleared. Refresh saved state; do not resend automatically.") }
            }
            return confirmed
        } catch {
            if dispatched { ChatLog.unconfirmed(error) }
            if !dispatched,let saved {
                do { try forwardJournal.removeUndispatched(saved,originalScope:receiptScope);if expected == connectionGeneration { pendingForwards.removeValue(forKey:saved.id) } }
                catch { if expected == connectionGeneration { forwardRecoveryError = NativeLocalizedStrings.text("An unsent forward record could not be cleared. Repair storage and refresh saved state.") } }
            }
            guard expected == connectionGeneration else { throw CancellationError() }
            if dispatched { throw NativeForwardFailure(uncertain:true,message:NativeLocalizedStrings.text("Delivery could not be confirmed for every destination. It may have succeeded in some or all conversations. This is saved across restarts. Use Pending actions to check each destination before forwarding again.")) }
            if error is CancellationError { throw error }
            throw NativeForwardFailure(uncertain:false,message:error.localizedDescription)
        }
    }
    private func resetEncryptedCreationRecovery() {
        encryptedConversationJournal.deactivate();encryptedConversationRecoveryScope = nil;pendingEncryptedConversationStarts = [:];encryptedConversationRecoveryError = nil
        encryptedCreationJournal.deactivate();encryptedCreationRecoveryScope = nil;pendingEncryptedCreations = [:];encryptedCreationRecoveryError = nil
    }
    private func restoreEncryptedCreationRecovery(scope:String?) {
        encryptedCreationRecoveryScope = scope;pendingEncryptedCreations = [:]
        guard let scope else { encryptedCreationRecoveryError = NativeLocalizedStrings.text("This account could not be identified for encrypted channel recovery. Encrypted creation is disabled.");return }
        do { pendingEncryptedCreations = Dictionary(uniqueKeysWithValues:try encryptedCreationJournal.activate(scope:scope).map { ($0.id,$0) });encryptedCreationRecoveryError = nil }
        catch { encryptedCreationRecoveryError = NativeLocalizedStrings.text("Saved encrypted channel creation state could not be loaded. Repair storage and refresh recovery before creating an encrypted channel.") }
    }
    func refreshEncryptedCreationRecovery(expectedGeneration:Int) throws {
        try checkConversationSession(expectedGeneration)
        guard !channelManagementBusy else { throw ChatAPIError.connection }
        restoreEncryptedCreationRecovery(scope:encryptedCreationRecoveryScope)
        if let error = encryptedCreationRecoveryError { throw ChatTransferError(message:error) }
    }
    func acknowledgeEncryptedCreation(_ intent:ChatEncryptedCreationIntent,expectedGeneration:Int) throws {
        try checkConversationSession(expectedGeneration)
        guard !channelManagementBusy,encryptedCreationRecoveryError == nil,pendingEncryptedCreations[intent.id] == intent,intent.ownerID == currentUserID else { throw ChatAPIError.connection }
        do { try encryptedCreationJournal.remove(intent);pendingEncryptedCreations.removeValue(forKey:intent.id) }
        catch { encryptedCreationRecoveryError = NativeLocalizedStrings.text("Saved encrypted channel creation state could not be updated. Repair storage and refresh recovery.");throw error }
    }
    private func checkEncryptedCreationContext(api:ChatAPIClient,expected:Int,keyEpoch:Int,ownerID:Int64,owner:ChatEncryptionKeyPair,permission:String = "channel_create") async throws {
        try checkConversationSession(expected);try checkCanInteract()
        guard !sending,encryptionUnlocked,keyEpoch == encryptionGeneration,currentUserID == ownerID else { throw CancellationError() }
        let permissions = try await api.channelPermissions();try checkConversationSession(expected)
        guard permissions.allows(permission) else { throw permission == "channel_join" ? ChatTransferError(interfaceKey:"Your account cannot join channels.") : ChatTransferError(interfaceKey:"Your account cannot create channels.") }
        let fresh = try await api.encryptionOwnerState(userID:ownerID);try checkConversationSession(expected);try checkCanInteract()
        guard !sending,encryptionUnlocked,keyEpoch == encryptionGeneration,currentUserID == ownerID,
              let cached = encryptionKeyPair,fresh.isInitialized,
              fresh == ChatEncryptionOwnerState(userID:ownerID,pair:owner),fresh == ChatEncryptionOwnerState(userID:ownerID,pair:cached),
              encryption.matchesUnlockedPublicKey(fresh.pair.public_key) else { throw ChatTransferError(interfaceKey:"Your encryption keys changed. Refresh your account and unlock encryption before creating a channel.") }
    }
    private func createEncryptedPrivateChannel(name:String,purpose:String,opening:Bool) async throws -> ChatChannel {
        let expected = accountGeneration,keyEpoch = encryptionGeneration
        if opening { try checkNoOpenEdit() }
        try refreshEncryptedCreationRecovery(expectedGeneration:expected)
        guard pendingEncryptedCreations.isEmpty else { throw ChatTransferError(interfaceKey:"An encrypted channel creation needs review. Check Pending actions before creating another encrypted channel.") }
        guard canCreateEncryptedChannel,let api = client,let ownerID = currentUserID,let owner = encryptionKeyPair else { throw ChatAPIError.connection }
        let name = name.trimmingCharacters(in:.whitespacesAndNewlines)
        if let error = ChatNamedChannelInput.validationError(name:name,purpose:purpose) { throw ChatTransferError(message:error) }
        channelManagementBusy = true;defer { if expected == accountGeneration { channelManagementBusy = false } }
        try await checkEncryptedCreationContext(api:api,expected:expected,keyEpoch:keyEpoch,ownerID:ownerID,owner:owner)
        let plan = try ChatEncryptedChannelCreation(owner:owner,encryption:encryption)
        var saved = try ChatEncryptedCreationIntent(plan:plan,ownerID:ownerID,owner:owner,name:name,purpose:purpose)
        let scope = encryptedCreationJournal.accountScope
        var dispatched = false,unsettled = false
        do {
            let channel = try await Self.dispatching(&unsettled) { try await api.createEncryptedNamedChannel(name:name,purpose:purpose,plan:plan,owner:owner,encryption:encryption,
                onDispatch:{
                    try self.checkConversationSession(expected)
                    do { try self.encryptedCreationJournal.rememberAsOnlyPending(saved) }
                    catch { self.encryptedCreationRecoveryError = NativeLocalizedStrings.text("The channel was not created because its recovery record could not be saved. Repair storage and refresh recovery.");throw error }
                    self.pendingEncryptedCreations[saved.id] = saved;dispatched = true
                    ChatRequestTrace.current?.restart()
                },onCreated:{ id,envelope in
                    guard envelope == saved.creatorEnvelope else { throw ChatAPIError.invalidResponse }
                    let updated = try saved.withChannelID(id)
                    try self.encryptedCreationJournal.replaceInScope(saved,with:updated,originalScope:scope)
                    saved = updated
                    if expected == self.accountGeneration { self.pendingEncryptedCreations[saved.id] = saved }
                },onJoinDispatch:{
                    try self.checkConversationSession(expected)
                    let attempted = try saved.recordingJoinAttempt()
                    try self.encryptedCreationJournal.replace(saved,with:attempted)
                    saved = attempted;self.pendingEncryptedCreations[saved.id] = saved
                },checkContinuation:{
                    try await self.checkEncryptedCreationContext(api:api,expected:expected,keyEpoch:keyEpoch,ownerID:ownerID,owner:owner)
                }) }
            try checkConversationSession(expected)
            guard saved.matches(channel) else { throw ChatAPIError.invalidResponse }
            let members = try await api.members(channelID:channel.id);try checkConversationSession(expected)
            guard canInteract,encryptionUnlocked,keyEpoch == encryptionGeneration,members.allSatisfy({ $0 > 0 }),Set(members).count == members.count,members.contains(ownerID) else { throw ChatAPIError.invalidResponse }
            let current = try await api.channels();try checkConversationSession(expected)
            guard current.filter({ $0.id == channel.id }).count == 1,let confirmed = current.first(where:{ $0.id == channel.id }),saved.matches(confirmed),
                  canInteract,encryptionUnlocked,keyEpoch == encryptionGeneration else { throw ChatAPIError.invalidResponse }
            do { try encryptedCreationJournal.remove(saved);pendingEncryptedCreations.removeValue(forKey:saved.id) }
            catch { encryptedCreationRecoveryError = NativeLocalizedStrings.text("The encrypted channel was created, but its saved warning could not be cleared. Repair storage and refresh recovery; do not repeat creation.") }
            channels = (channels.filter { $0.id != confirmed.id } + [confirmed]).sorted { title($0).localizedCaseInsensitiveCompare(title($1)) == .orderedAscending }
            if opening { if selection == channel.id { loadSelection() } else { selection = channel.id } }
            return confirmed
        } catch {
            if dispatched { ChatLog.unconfirmed(error) }
            if dispatched,!unsettled,saved.channelID == nil {
                dispatched = false
                do { try encryptedCreationJournal.removeUndispatched(saved,originalScope:scope);if expected == accountGeneration { pendingEncryptedCreations.removeValue(forKey:saved.id) } }
                catch { if expected == accountGeneration { encryptedCreationRecoveryError = NativeLocalizedStrings.text("Saved encrypted channel creation state could not be updated. Repair storage and refresh recovery.") } }
            }
            guard expected == accountGeneration else { throw CancellationError() }
            if dispatched { throw ChatTransferError(interfaceKey:"Encrypted channel creation could not be fully confirmed. Its recovery record is saved. Use Pending actions to check status before creating another channel.") }
            throw error
        }
    }
    private func unjoinedEncryptedCreation(_ intent:ChatEncryptedCreationIntent,api:ChatAPIClient,expected:Int) async throws -> ChatChannel {
        let available = try await api.channels();try checkConversationSession(expected)
        guard available.allSatisfy({ $0.id > 0 }),Set(available.map(\.id)).count == available.count,
              let channel = available.first(where:{ $0.id == intent.channelID }),intent.matchesUnjoined(channel) else {
            throw ChatTransferError(interfaceKey:"This channel is not confirmed unjoined with its original details. Check status first. No join was sent.")
        }
        return channel
    }
    func prepareEncryptedCreationJoin(_ intent:ChatEncryptedCreationIntent,expectedGeneration:Int) async throws -> ChatEncryptedCreationJoinReview {
        try refreshEncryptedCreationRecovery(expectedGeneration:expectedGeneration)
        guard pendingEncryptedCreations[intent.id] == intent,intent.ownerID == currentUserID,intent.channelID != nil,
              canInteract,!sending,encryptionUnlocked,let api = client,let owner = encryptionKeyPair else { throw ChatAPIError.connection }
        let keyEpoch = encryptionGeneration
        channelManagementBusy = true;defer { if expectedGeneration == accountGeneration { channelManagementBusy = false } }
        try await checkEncryptedCreationContext(api:api,expected:expectedGeneration,keyEpoch:keyEpoch,ownerID:intent.ownerID,owner:owner,permission:"channel_join")
        let channel = try await unjoinedEncryptedCreation(intent,api:api,expected:expectedGeneration)
        guard encryptionUnlocked,keyEpoch == encryptionGeneration,intent.matchesOwnerKey(owner),encryption.matchesUnlockedPublicKey(owner.public_key) else { throw ChatCryptoError.invalidKey }
        try encryption.validateChannelEnvelope(intent.creatorEnvelope)
        return .init(intent:intent,channel:channel,owner:owner,accountGeneration:expectedGeneration,keyGeneration:keyEpoch)
    }
    /// A new manual action after fresh review. One join attempt is persisted
    /// before dispatch, never retried automatically, and uses the original key.
    func finishEncryptedCreationJoin(_ review:ChatEncryptedCreationJoinReview) async throws {
        let expected = review.accountGeneration,keyEpoch = review.keyGeneration,intent = review.intent
        try refreshEncryptedCreationRecovery(expectedGeneration:expected)
        guard pendingEncryptedCreations[intent.id] == intent,intent.ownerID == currentUserID,intent.matchesUnjoined(review.channel),
              canInteract,!sending,encryptionUnlocked,keyEpoch == encryptionGeneration,let api = client else { throw ChatAPIError.connection }
        channelManagementBusy = true;defer { if expected == accountGeneration { channelManagementBusy = false } }
        try await checkEncryptedCreationContext(api:api,expected:expected,keyEpoch:keyEpoch,ownerID:intent.ownerID,owner:review.owner,permission:"channel_join")
        let channel = try await unjoinedEncryptedCreation(intent,api:api,expected:expected)
        try await checkEncryptedCreationContext(api:api,expected:expected,keyEpoch:keyEpoch,ownerID:intent.ownerID,owner:review.owner,permission:"channel_join")
        guard intent.matchesOwnerKey(review.owner),encryption.matchesUnlockedPublicKey(review.owner.public_key) else { throw ChatCryptoError.invalidKey }
        try encryption.validateChannelEnvelope(intent.creatorEnvelope)
        let attempted = try intent.recordingJoinAttempt()
        do { try encryptedCreationJournal.replace(intent,with:attempted) }
        catch { encryptedCreationRecoveryError = NativeLocalizedStrings.text("No join was sent because its recovery record could not be updated. Repair storage and refresh recovery.");throw error }
        pendingEncryptedCreations[intent.id] = attempted
        do {
            try await api.joinEncryptedCreatedChannel(attempted,channel:channel)
            try checkConversationSession(expected)
            guard encryptionUnlocked,keyEpoch == encryptionGeneration else { throw CancellationError() }
            let before = try await api.channels();try checkConversationSession(expected)
            guard before.filter({ $0.id == intent.channelID }).count == 1,let joined = before.first(where:{ $0.id == intent.channelID }),attempted.matches(joined) else { throw ChatAPIError.invalidResponse }
            let members = try await api.members(channelID:joined.id);try checkConversationSession(expected)
            guard members.allSatisfy({ $0 > 0 }),Set(members).count == members.count,members.contains(intent.ownerID) else { throw ChatAPIError.invalidResponse }
            let after = try await api.channels();try checkConversationSession(expected)
            guard after.filter({ $0.id == joined.id }).count == 1,let confirmed = after.first(where:{ $0.id == joined.id }),attempted.matches(confirmed),
                  canInteract,encryptionUnlocked,keyEpoch == encryptionGeneration else { throw ChatAPIError.invalidResponse }
            try encryption.validateChannelEnvelope(attempted.creatorEnvelope)
            do { try encryptedCreationJournal.remove(attempted);pendingEncryptedCreations.removeValue(forKey:intent.id) }
            catch { encryptedCreationRecoveryError = NativeLocalizedStrings.text("Joining was confirmed, but its saved warning could not be cleared. Repair storage and refresh recovery; do not repeat the join.") }
            channels = (channels.filter { $0.id != confirmed.id } + [confirmed]).sorted { title($0).localizedCaseInsensitiveCompare(title($1)) == .orderedAscending }
        } catch {
            guard expected == accountGeneration else { throw CancellationError() }
            throw ChatTransferError(interfaceKey:"Joining could not be fully confirmed. The original encrypted key and this attempt remain saved. Check status before reviewing another manual join; no automatic retry was made.")
        }
    }

    /// Read-only confirmation. Unknown IDs are never guessed from a matching name.
    /// No join, create, invite or key mutation is replayed, even while unlocked.
    func checkEncryptedCreationStatus(_ intent:ChatEncryptedCreationIntent,expectedGeneration:Int) async throws {
        try refreshEncryptedCreationRecovery(expectedGeneration:expectedGeneration)
        guard pendingEncryptedCreations[intent.id] == intent,intent.ownerID == currentUserID,let api = client else { throw ChatAPIError.connection }
        guard let id = intent.channelID else { throw ChatTransferError(interfaceKey:"The server did not return a channel ID. Check your channels in the official app before clearing this warning. No channel was created or joined by this check.") }
        channelManagementBusy = true;defer { if expectedGeneration == accountGeneration { channelManagementBusy = false } }
        let before = try await api.channels();try checkConversationSession(expectedGeneration)
        let matches = before.filter { $0.id == id }
        guard matches.count == 1,let channel = matches.first,intent.matches(channel) else { throw ChatTransferError(interfaceKey:"The encrypted channel is not confirmed joined with its original keys and details. If it is still unjoined, unlock encryption and review Finish joining. No creation or join was repeated.") }
        let members = try await api.members(channelID:id);try checkConversationSession(expectedGeneration)
        guard members.allSatisfy({ $0 > 0 }),Set(members).count == members.count,members.contains(intent.ownerID) else { throw ChatAPIError.invalidResponse }
        let after = try await api.channels();try checkConversationSession(expectedGeneration)
        guard after.filter({ $0.id == id }).count == 1,let current = after.first(where:{ $0.id == id }),intent.matches(current),pendingEncryptedCreations[intent.id] == intent else { throw ChatAPIError.invalidResponse }
        do { try encryptedCreationJournal.remove(intent);pendingEncryptedCreations.removeValue(forKey:intent.id) }
        catch { encryptedCreationRecoveryError = NativeLocalizedStrings.text("The channel is confirmed joined, but its saved warning could not be cleared. Repair storage and refresh recovery.") }
        // A status check deliberately preserves the user's conversation and drafts.
    }

    private func resetInvitationRecovery() {
        invitationJournal.deactivate();invitationRecoveryScope = nil;pendingInvitations = [:];invitationRecoveryError = nil
    }
    private func restoreInvitationRecovery(scope:String?) {
        invitationRecoveryScope = scope;pendingInvitations = [:]
        guard let scope else { invitationRecoveryError = NativeLocalizedStrings.text("This account could not be identified for invitation recovery. Adding people is disabled.");return }
        do { pendingInvitations = Dictionary(uniqueKeysWithValues:try invitationJournal.activate(scope:scope).map { ($0.channelID,$0) });invitationRecoveryError = nil }
        catch { invitationRecoveryError = NativeLocalizedStrings.text("Saved invitation state could not be loaded. Repair storage and refresh saved state before adding people.") }
    }
    func refreshInvitationRecovery(expectedGeneration:Int) throws {
        try checkConversationSession(expectedGeneration)
        guard !channelManagementBusy else { throw ChatAPIError.connection }
        restoreInvitationRecovery(scope:invitationRecoveryScope)
        if let invitationRecoveryError { throw ChatTransferError(message:invitationRecoveryError) }
    }
    func acknowledgeInvitationOutcome(_ intent:ChatChannelInvitationIntent,expectedGeneration:Int) throws {
        try checkConversationSession(expectedGeneration)
        guard !channelManagementBusy,invitationRecoveryError == nil,pendingInvitations[intent.channelID] == intent else { throw ChatAPIError.connection }
        do { try invitationJournal.remove(intent);pendingInvitations.removeValue(forKey:intent.channelID) }
        catch { invitationRecoveryError = NativeLocalizedStrings.text("Saved invitation state could not be updated. Repair storage and refresh saved state.");throw error }
    }
    func invitedNames(_ ids:[Int64]) -> String {
        ids.map { id in directory.first(where:{ $0.user_id == id }).map(displayName) ?? NativeLocalizedStrings.integer("User %lld",id) }.sorted().joined(separator:", ")
    }
    func checkInvitationStatus(_ intent:ChatChannelInvitationIntent,expectedGeneration:Int) async throws {
        try refreshInvitationRecovery(expectedGeneration:expectedGeneration)
        guard pendingInvitations[intent.channelID] == intent,let api = client,let owner = currentUserID else { throw ChatAPIError.connection }
        channelManagementBusy = true;defer { if expectedGeneration == accountGeneration { channelManagementBusy = false } }
        let available = try await api.channels();try checkConversationSession(expectedGeneration)
        guard intent.matchesExactly(available) else { throw ChatTransferError(interfaceKey:"This channel changed or is no longer available. Check its members in the official client before clearing this warning.") }
        let ids = try await api.members(channelID:intent.channelID);try checkConversationSession(expectedGeneration)
        guard ids.allSatisfy({ $0 > 0 }),Set(ids).count == ids.count,ids.contains(owner) else { throw ChatAPIError.invalidResponse }
        let missing = invitedNames(intent.members.filter { !ids.contains($0) })
        guard missing.isEmpty else {
            throw ChatTransferError(message:NativeLocalizedStrings.object("Not in the channel yet: %@. No invitation was repeated. Check the member list before clearing this warning.",missing))
        }
        let current = try await api.channels();try checkConversationSession(expectedGeneration)
        guard intent.matchesExactly(current),pendingInvitations[intent.channelID] == intent else { throw ChatAPIError.invalidResponse }
        do { try invitationJournal.remove(intent);pendingInvitations.removeValue(forKey:intent.channelID) }
        catch { invitationRecoveryError = NativeLocalizedStrings.text("Membership was confirmed, but the saved invitation warning could not be cleared. Repair storage and refresh saved state.") }
    }
    private func resetForwardRecovery() {
        forwardJournal.deactivate();forwardRecoveryScope = nil;pendingForwards = [:];forwardRecoveryError = nil;forwardRecoveryBusy = false
    }
    private func restoreForwardRecovery(scope:String?) {
        forwardRecoveryScope = scope;pendingForwards = [:]
        guard let scope else { forwardRecoveryError = NativeLocalizedStrings.text("The account could not be identified for forwarding recovery. Forwarding is disabled.");return }
        do { pendingForwards = Dictionary(uniqueKeysWithValues:try forwardJournal.activate(scope:scope).map { ($0.id,$0) });forwardRecoveryError = nil }
        catch { forwardRecoveryError = NativeLocalizedStrings.text("Saved forwarding state could not be loaded. Repair storage and refresh saved state before forwarding.") }
    }
    func refreshForwardRecovery(expectedGeneration:Int) throws {
        try checkConversationSession(expectedGeneration)
        guard !forwardRecoveryBusy else { throw ChatAPIError.connection }
        restoreForwardRecovery(scope:forwardRecoveryScope)
        if let forwardRecoveryError { throw ChatTransferError(message:forwardRecoveryError) }
    }
    private func requireForwardReviewCleared(sourceID:Int64,channelID:Int64) throws {
        if let forwardRecoveryError { throw ChatTransferError(message:forwardRecoveryError) }
        guard !pendingForwards.values.contains(where:{ $0.sourceID == sourceID && $0.sourceChannelID == channelID }) else {
            throw NativeForwardFailure(uncertain:true,message:NativeLocalizedStrings.text("A previous forward of this message is unconfirmed. Open Pending actions to check its status or acknowledge the outcome before another manual attempt."))
        }
    }
    func acknowledgeForwardOutcome(_ intent:ChatForwardIntent,expectedGeneration:Int) throws {
        try checkConversationSession(expectedGeneration)
        guard !forwardRecoveryBusy,forwardRecoveryError == nil,pendingForwards[intent.id] == intent,!pendingMessageActions.contains(intent.sourceID) else { throw ChatAPIError.connection }
        do { try forwardJournal.remove(intent);pendingForwards.removeValue(forKey:intent.id) }
        catch { forwardRecoveryError = NativeLocalizedStrings.text("Saved forwarding state could not be updated. Repair storage and refresh saved state.");throw error }
    }
    @discardableResult func checkForwardStatus(_ intent:ChatForwardIntent,expectedGeneration:Int) async throws -> [ChatPost] {
        try refreshForwardRecovery(expectedGeneration:expectedGeneration)
        guard pendingForwards[intent.id] == intent,!pendingMessageActions.contains(intent.sourceID),let api = client,let me = currentUserID else { throw ChatAPIError.connection }
        forwardRecoveryBusy = true
        defer { if expectedGeneration == accountGeneration { forwardRecoveryBusy = false } }
        let available = try await api.channels();try checkConversationSession(expectedGeneration)
        guard available.contains(where:{ $0.id == intent.sourceChannelID && ChatForwardPolicy.source($0) }),
              intent.targets.allSatisfy({ id in available.contains { $0.id == id && ChatForwardPolicy.destination($0) } }) else {
            throw ChatTransferError(interfaceKey:"A conversation is no longer readable here. Check the outcome in the official client before clearing this warning.")
        }
        let source = try await api.post(channelID:intent.sourceChannelID,postID:intent.sourceID,threadID:intent.sourceThreadID > 0 ? intent.sourceThreadID : nil)
        try checkConversationSession(expectedGeneration)
        let users = try await api.users();try checkConversationSession(expectedGeneration)
        guard intent.matchesSource(source),
              ChatForwardPolicy.supports(source,channel:available.first { $0.id == intent.sourceChannelID },users:users) else {
            throw ChatTransferError(interfaceKey:"The saved forward cannot be matched to the current source. Check each destination before clearing this warning.")
        }
        var confirmed:[ChatPost] = []
        for id in intent.targets {
            let page = try await api.posts(channelID:id);try checkConversationSession(expectedGeneration)
            let copies = page.filter { intent.newerThanBaseline($0) && ChatForwardPolicy.receipt($0,source:source,channelID:id,userID:me,previous:Set(intent.previousIDs[String(id)] ?? [])) }
            guard copies.count == 1 else { throw ChatTransferError(interfaceKey:"Delivery is still unconfirmed for every destination. No request was repeated. Check the conversations manually if the copies are outside recent history.") }
            confirmed.append(copies[0])
        }
        guard pendingForwards[intent.id] == intent else { throw CancellationError() }
        do { try forwardJournal.remove(intent);pendingForwards.removeValue(forKey:intent.id) }
        catch { forwardRecoveryError = NativeLocalizedStrings.text("All forwarded copies were confirmed, but the saved warning could not be cleared. Repair storage and refresh saved state.") }
        return confirmed
    }
    func canKeepPinOnTop(_ post: ChatPost) -> Bool { canPin(post) && post.isPinned }
    private func canReadPinState(_ post: ChatPost) -> Bool {
        canReadMessageActionSource(post) && !post.isReply
            && canBrowsePinsAndFiles(post.channel_id)
    }
    @discardableResult func refreshPinState(_ post: ChatPost) async -> Bool {
        guard canReadPinState(post), !pendingMessageActions.contains(post.id), let api = client else { return false }
        error = nil
        let epoch = connectionGeneration
        do {
            try await confirmMessageChange(post, using: api, generation: epoch) { fresh in
                canReadPinState(fresh) && fresh.id == post.id && fresh.channel_id == post.channel_id
            }
            pinStateNeedsRefresh.remove(post.id); return true
        } catch {
            if epoch == connectionGeneration { self.error = "Could not verify the pin state. Refresh again when connected." }
            return false
        }
    }
    @discardableResult func setPinSticky(_ post: ChatPost, enabled: Bool) async -> Bool {
        guard canKeepPinOnTop(post), let api = client else { return false }
        let epoch = connectionGeneration; var dispatched = false
        pendingMessageActions.insert(post.id); error = nil
        defer { if epoch == connectionGeneration { pendingMessageActions.remove(post.id) } }
        do {
            let fresh = try await api.post(channelID: post.channel_id, postID: post.id)
            try Task.checkCancellation(); try checkConversationSession(epoch)
            guard canInteract, canReadPinState(fresh), fresh.channel_id == post.channel_id, fresh.id == post.id,
                  fresh.isPinned, fresh.last_pin_at == post.last_pin_at else { throw ChatAPIError.invalidResponse }
            if (fresh.is_sticky == true) != enabled {
                guard (fresh.is_sticky == true) == (post.is_sticky == true) else { throw ChatAPIError.invalidResponse }
                try await Self.dispatching(&dispatched) { try await api.setPinSticky(postID: post.id, enabled: enabled) }
            }
            try Task.checkCancellation(); try checkConversationSession(epoch)
            // The change itself causes a live update, which can replace the first read.
            try await ChatConfirmation.settled(after:dispatched) {
                try await confirmMessageChange(post, using: api, generation: epoch) { updated in
                    canInteract && canReadPinState(updated) && updated.channel_id == post.channel_id && updated.id == post.id
                        && updated.isPinned && (updated.is_sticky == true) == enabled
                }
            }
            pinStateNeedsRefresh.remove(post.id); return true
        } catch {
            guard epoch == connectionGeneration else { return false }
            if dispatched { ChatLog.unconfirmed(error) }
            if dispatched { pinStateNeedsRefresh.insert(post.id) }
            self.error = dispatched ? "Could not confirm the keep-on-top change. Refresh this message’s pin state before trying again." : Self.unchangedMessage(error)
            return false
        }
    }
    @discardableResult func setPinned(_ post:ChatPost,enabled:Bool) async -> Bool {
        guard canPin(post),let api = client else { return false }
        let expected = connectionGeneration
        pendingMessageActions.insert(post.id);error = nil
        defer { if connectionGeneration == expected { pendingMessageActions.remove(post.id) } }
        var dispatched = false
        do {
            try await Self.dispatching(&dispatched) { try await api.setPinned(postID:post.id,enabled:enabled) }
            try await ChatConfirmation.settled(after:dispatched) {
                try await confirmMessageChange(post, using: api, generation: expected) { updated in
                    self.canReadPinState(updated) && updated.isPinned == enabled
                }
            }
            return true
        } catch {
            guard connectionGeneration == expected else { return false }
            if dispatched { ChatLog.unconfirmed(error) }
            if dispatched, canReadPinState(post) { pinStateNeedsRefresh.insert(post.id) }
            self.error = post.hasDeletedSource(in: deletedPostIDs) ? NativeLocalizedStrings.text("Message no longer available")
                : dispatched ? "Could not confirm this pin change. Refresh before trying again." : Self.unchangedMessage(error)
            return false
        }
    }
    func snippetDraftKey(channelID:Int64,rootID:Int64?)->String { "\(channelID):\(rootID ?? 0)" }
    func canPasteSnippet(inThread: Bool) -> Bool {
        pastedSnippet == nil && canCreateSnippet(inThread: inThread) && !isEditingMessage
            && selectedChannel?.supportsSnippetReading == true && selection.map(canRead) == true
    }

    func reviewPastedText(_ text: String, inThread: Bool) {
        guard canPasteSnippet(inThread: inThread), let channel = selectedChannel, !text.isEmpty else { return }
        let filename = NativePastedSnippet.filename()
        if text.utf8.count >= NativeSnippetDraft.maximumBytes {
            prepareComposerAttachments([.text(text, filename: filename)], channel: channel, inThread: inThread)
        } else {
            pastedSnippet = NativePastedSnippet(channelID: channel.id, rootID: inThread ? threadRoot?.id : nil,
                                               draft: NativeSnippetDraft(filename: filename, content: text))
        }
    }

    func canCreateSnippet(inThread:Bool = false)->Bool {
        canInteract && selectedConversationIsWritable && selectedChannel?.encrypted == false && !sending && !uploading && !preparingComposerAttachment && attachmentBatch == nil
            && (!inThread || canComposeInThread)
    }
    private func snippetScopeAllows(_ post:ChatPost) -> Bool {
        post.channel_id == selection && canReadMessageActionSource(post)
            && ChatSnippetRevision(post) != nil && channels.first(where:{ $0.id == post.channel_id })?.supportsSnippetReading == true
    }
    private func knownSnippetRevisionsMatch(postID:Int64,channelID:Int64,allowed:[ChatSnippetRevision]) -> Bool {
        let cached = posts + replies + [threadRoot,documentPreviewPost].compactMap { $0 }
        return cached.filter { $0.id == postID && $0.channel_id == channelID }.allSatisfy { post in
            ChatSnippetRevision(post).map { allowed.contains($0) } == true
        }
    }
    func canReadSnippet(_ post:ChatPost)->Bool {
        guard snippetScopeAllows(post),let revision = ChatSnippetRevision(post) else { return false }
        return knownSnippetRevisionsMatch(postID:post.id,channelID:post.channel_id,allowed:[revision])
    }
    func canEditSnippet(_ post:ChatPost)->Bool { canReadSnippet(post) && canEditOrDeleteMessage(post) }
    private func freshSnippetChannel(_ post:ChatPost,type:String,api:ChatAPIClient,expected:Int) async throws {
        let available = try await api.channels();try checkConversationSession(expected)
        guard available.allSatisfy({ $0.id > 0 }),Set(available.map(\.id)).count == available.count,
              let channel = available.first(where:{ $0.id == post.channel_id }),channel.type == type,channel.supportsSnippetReading else {
            throw ChatTransferError(interfaceKey:"This conversation is no longer available for snippets. Refresh before continuing.")
        }
    }
    func isCurrentSnippetReview(_ review:ChatSnippetReview,post:ChatPost) -> Bool {
        review.accountGeneration == accountGeneration && ChatSnippetRevision(post) == review.revision && canReadSnippet(post)
            && channels.first(where:{ $0.id == post.channel_id })?.type == review.channelType
    }
    func snippetSnapshot(_ post:ChatPost) async throws -> ChatSnippetSnapshot {
        guard canReadSnippet(post),let revision = ChatSnippetRevision(post),let api = client,
              let channel = channels.first(where:{ $0.id == post.channel_id }) else { throw ChatAPIError.connection }
        let expected = accountGeneration
        try await freshSnippetChannel(post,type:channel.type,api:api,expected:expected)
        guard canReadSnippet(post),channels.first(where:{ $0.id == post.channel_id })?.type == channel.type else { throw CancellationError() }
        let before = try await api.post(channelID:post.channel_id,postID:post.id,threadID:post.thread_id);try checkConversationSession(expected)
        guard ChatSnippetRevision(before) == revision,canReadSnippet(post) else { throw ChatTransferError(interfaceKey:"This snippet changed. Refresh the conversation before opening or copying it.") }
        let text = try await api.snippetText(postID:post.id);try checkConversationSession(expected)
        guard canReadSnippet(post),channels.first(where:{ $0.id == post.channel_id })?.type == channel.type else { throw CancellationError() }
        let after = try await api.post(channelID:post.channel_id,postID:post.id,threadID:post.thread_id);try checkConversationSession(expected)
        guard ChatSnippetRevision(after) == revision,canReadSnippet(post) else { throw ChatTransferError(interfaceKey:"This snippet changed while loading. Refresh before continuing.") }
        try await freshSnippetChannel(post,type:channel.type,api:api,expected:expected)
        guard canReadSnippet(post),channels.first(where:{ $0.id == post.channel_id })?.type == channel.type else { throw CancellationError() }
        return .init(content:text,review:.init(revision:revision,contentDigest:ChatSnippetRevision.digest(text),channelType:channel.type,accountGeneration:expected))
    }
    func snippetText(_ post:ChatPost) async throws -> String { try await snippetSnapshot(post).content }
    func copySnippet(_ post:ChatPost,writeText:@MainActor (String)->Bool = { value in
        NSPasteboard.general.clearContents();return NSPasteboard.general.setString(value,forType:.string)
    }) async throws {
        let clipboard = NSPasteboard.general.changeCount
        let snapshot = try await snippetSnapshot(post)
        try checkConversationSession(snapshot.review.accountGeneration)
        guard isCurrentSnippetReview(snapshot.review,post:post) else { throw CancellationError() }
        // Something copied while this was loading is newer.
        guard NSPasteboard.general.changeCount == clipboard else { return }
        guard writeText(snapshot.content) else { throw ChatTransferError(interfaceKey:"The snippet could not be copied. Try copying again.") }
    }
    var snippetRecoveryAccountScope:String? { account.flatMap { ChatNotificationAccountScope.make(account:$0,userID:userID) } }
    func createSnippet(_ draft:NativeSnippetDraft,inThread:Bool,preservingStoredDraft:Bool = false) async throws -> ChatPost {
        guard canCreateSnippet(inThread:inThread),let api = client,let channelID = selection,let connectionID = live?.connectionID else { throw ChatAttachmentPreflightFailure(ChatAPIError.connection) }
        let draft = try draft.validated(),expected = connectionGeneration,root = inThread ? threadRoot : nil
        let reader = historyViewportToken
        let file = try Result { try draft.writeTemporary() }.mapError(ChatAttachmentPreflightFailure.init).get(),transferID = UUID();defer { NativeSnippetTemporaryFiles.shared.remove(file) }
        sending = true;uploading = true;uploadProgress = ChatUploadProgress(id:transferID);defer { if expected == connectionGeneration { sending = false;uploading = false;uploadProgress = nil } }
        let post = try await api.uploadAttachment(channelID:channelID,file:file,caption:draft.caption,connectionID:connectionID,threadID:root?.id ?? 0,fileType:.plainText,onProgress:{ [weak self] sent,total in
            Task { @MainActor in guard let self,self.connectionGeneration == expected else { return };self.uploadProgress?.update(id:transferID,sent:sent,total:total) }
        })
        try checkConversationSession(expected)
        guard post.file_props?.is_snippet == true,post.file_props?.name == draft.filename,post.message == draft.caption else { throw ChatAPIError.invalidResponse }
        let text = try await api.snippetText(postID:post.id)
        try checkConversationSession(expected)
        guard text.utf8.elementsEqual(draft.content.utf8) else { throw ChatAPIError.invalidResponse }
        if !preservingStoredDraft { snippetDrafts[snippetDraftKey(channelID:channelID,rootID:root?.id)] = nil }
        if selection == channelID {
            let key = UUID();canonicalReadKeys[post.id] = key;applyCanonical(post,readKey:key)
            if let root,threadRoot?.id == root.id { refreshThreadHeader(channelID:channelID,rootID:root.id);if threadViewingContext { await openThread(root,preservingPendingNavigation:true) } else { returnToLatestAfterReply(in: root.id) } }
            else if root == nil { returnToLatestAfterSend(from: reader) }
        }
        return post
    }
    func editSnippet(_ post:ChatPost,draft:NativeSnippetDraft,review:ChatSnippetReview? = nil) async throws {
        guard let api = client,let original = ChatSnippetRevision(post) else { throw ChatAPIError.connection }
        guard canEditSnippet(post) else { throw ChatSnippetEditFailure(uncertain:false,message:NativeLocalizedStrings.text("This snippet is no longer available for editing. Refresh the conversation; your draft stays in this editor.")) }
        let value = try draft.validated(),expected = accountGeneration
        if let review,(!isCurrentSnippetReview(review,post:post) || review.revision != original) { throw ChatSnippetEditFailure(uncertain:false,message:NativeLocalizedStrings.text("This snippet changed. Reopen it to review the latest version; your draft stays in this editor.")) }
        pendingMessageActions.insert(post.id);defer { if expected == accountGeneration { pendingMessageActions.remove(post.id) } }
        var dispatched = false
        do {
            let fresh = try await snippetSnapshot(post);try checkConversationSession(expected)
            if let review,fresh.review.contentDigest != review.contentDigest { throw ChatSnippetEditFailure(uncertain:false,message:NativeLocalizedStrings.text("This snippet was edited elsewhere. Reopen it to review the latest code; your draft stays in this editor.")) }
            guard canInteract,snippetScopeAllows(post),original.creatorID == currentUserID else { throw CancellationError() }
            guard messagePolicyAllowsChanges(to: post) else {
                throw ChatSnippetEditFailure(uncertain:false,message:NativeLocalizedStrings.text("This snippet is no longer available for editing. Refresh the conversation; your draft stays in this editor."))
            }
            do { try await Self.dispatching(&dispatched) { try await api.setSnippet(postID:post.id,draft:value) } }
            catch ChatAPIError.server(let code) { dispatched = false;throw ChatAPIError.server(code) }
            catch let failure as ChatAPIError where dispatched && failure.mayHaveAppliedMutation {
                // The change may have been saved. The read below tells.
            }
            try checkConversationSession(expected)
            guard snippetScopeAllows(post) else { throw CancellationError() }
            let updated = try await api.post(channelID:post.channel_id,postID:post.id,threadID:post.thread_id);try checkConversationSession(expected)
            guard let revision = ChatSnippetRevision(updated),revision.sameIdentity(as:original),snippetScopeAllows(updated),
                  updated.file_props?.name?.utf8.elementsEqual(value.filename.utf8) == true,updated.message.utf8.elementsEqual(value.caption.utf8) else { throw ChatAPIError.invalidResponse }
            let text = try await api.snippetText(postID:post.id);try checkConversationSession(expected)
            guard snippetScopeAllows(updated) else { throw CancellationError() }
            let final = try await api.post(channelID:post.channel_id,postID:post.id,threadID:post.thread_id);try checkConversationSession(expected)
            guard ChatSnippetRevision(final) == revision,text.utf8.elementsEqual(value.content.utf8),snippetScopeAllows(final) else { throw ChatAPIError.invalidResponse }
            try await freshSnippetChannel(post,type:fresh.review.channelType,api:api,expected:expected)
            guard snippetScopeAllows(final),knownSnippetRevisionsMatch(postID:post.id,channelID:post.channel_id,allowed:[original,revision]),
                  channels.first(where:{ $0.id == post.channel_id })?.type == fresh.review.channelType else { throw CancellationError() }
            let key = UUID();canonicalReadKeys[post.id] = key;applyCanonical(final,readKey:key)
        } catch {
            guard expected == accountGeneration else { throw CancellationError() }
            if dispatched { ChatLog.unconfirmed(error) }
            if dispatched { throw ChatSnippetEditFailure(uncertain:true,message:NativeLocalizedStrings.text("This edit could not be confirmed. Check the conversation before saving again; your draft stays in this editor.")) }
            if let error = error as? ChatTransferError { throw ChatSnippetEditFailure(uncertain:false,message:NativeLocalizedStrings.object("%@ Your draft stays in this editor.",error.message)) }
            throw error
        }
    }

    func loadedPost(_ post:ChatPost) -> ChatPost { readerPost(for:post) ?? post }
    /// Settles an edit whose result is unknown, without sending anything. Nil means that the server has this draft.
    /// Otherwise the snippet is as it was, or as `sent`, and the returned review allows saving again.
    func checkSnippetEdit(_ post:ChatPost,draft:NativeSnippetDraft,sent:NativeSnippetDraft? = nil,review:ChatSnippetReview) async throws -> ChatSnippetReview? {
        guard let api = client,snippetScopeAllows(post),!pendingMessageActions.contains(post.id) else { throw ChatAPIError.connection }
        let value = try draft.validated(),expected = accountGeneration,key = UUID()
        canonicalReadKeys[post.id] = key
        let current = try await api.post(channelID:post.channel_id,postID:post.id,threadID:post.thread_id);try checkConversationSession(expected)
        guard ChatSnippetRevision(current)?.sameIdentity(as:review.revision) == true else { throw ChatAPIError.invalidResponse }
        applyCanonical(current,readKey:key)
        let snapshot = try await snippetSnapshot(current)
        func reads(_ value:NativeSnippetDraft) -> Bool {
            current.file_props?.name?.utf8.elementsEqual(value.filename.utf8) == true && current.message.utf8.elementsEqual(value.caption.utf8)
                && snapshot.content.utf8.elementsEqual(value.content.utf8)
        }
        if reads(value) { return nil }
        // The person's own change arrived, and they have typed more since.
        if let sent = try? sent?.validated(),reads(sent) { return snapshot.review }
        guard snapshot.review.revision == review.revision,snapshot.review.contentDigest == review.contentDigest else {
            throw ChatSnippetEditFailure(uncertain:false,message:NativeLocalizedStrings.text("This snippet was edited elsewhere. Reopen it to review the latest code; your draft stays in this editor."))
        }
        return snapshot.review
    }

    var canCreatePoll:Bool {
        canInteract && selectedConversationIsWritable && selectedChannel?.encrypted == false && !sending && !uploading && attachmentBatch == nil && !preparingComposerAttachment
    }
    private func pollContentWasRemoved(_ post: ChatPost) -> Bool {
        post.type == "vote" && (post.isDeletedPoll || readerPost(for: post)?.isDeletedPoll == true)
    }

    func canReadPoll(_ post:ChatPost)->Bool {
        connected && post.channel_id == selection && canRead(post.channel_id) && channels.first(where:{ $0.id == post.channel_id })?.encrypted == false
            && post.type == "vote" && !pollContentWasRemoved(post)
            && !post.hasDeletedSource(in: deletedPostIDs)
    }
    func canReadNotice(_ notice: ChatPost, reference: ChatNoticeReference) -> Bool {
        connected && selection == reference.channelID && canRead(reference.channelID)
            && selectedChannel?.is_joined != false && (reference.kind != .poll || selectedChannel?.encrypted == false)
            && notice.noticeReference == reference && !notice.hasDeletedSource(in: deletedPostIDs)
            && readerPost(for: notice)?.noticeReference == reference
    }

    func canDisplayNoticeSource(_ post: ChatPost, reference: ChatNoticeReference) -> Bool {
        reference.matches(post) && !post.hasDeletedSource(in: deletedPostIDs)
            && (post.type != "vote" || selectedChannel?.encrypted == false)
    }

    func loadedNoticeTarget(_ reference: ChatNoticeReference) -> ChatPost? {
        if let root = threadRoot, root.channel_id == reference.channelID, root.id == reference.postID {
            return readerPost(for: root)
        }
        return (reference.kind == .reply || reference.threadID != nil ? replies : posts).first { $0.channel_id == reference.channelID && $0.id == reference.postID }
    }

    func resolveNotice(_ notice: ChatPost, reference: ChatNoticeReference) async throws -> ChatPost? {
        guard canReadNotice(notice, reference: reference), let api = client else { throw CancellationError() }
        let account = connectionGeneration, navigation = generation, keys = encryptionGeneration
        let result: ChatPost?
        if let loaded = loadedNoticeTarget(reference) {
            result = loaded
        } else {
            guard !deletedPostIDs.contains(reference.postID), reference.threadID.map(deletedPostIDs.contains) != true else { return nil }
            let fresh = try await api.exactContextPost(channelID: reference.channelID, postID: reference.postID,
                                                      requiresRoot: reference.kind != .reply && reference.threadID == nil, threadID: reference.threadID)
            try checkConversationSession(account)
            guard navigation == generation, keys == encryptionGeneration, canReadNotice(notice, reference: reference) else { throw CancellationError() }
            result = loadedNoticeTarget(reference) ?? fresh
        }
        guard let result, canDisplayNoticeSource(result, reference: reference) else { return nil }
        return result
    }

    func openNoticeSource(_ displayed: ChatPost?, notice: ChatPost, reference: ChatNoticeReference, account: Int) async throws {
        let location = generation, thread = threadGeneration, keys = encryptionGeneration
        guard account == accountGeneration, !isEditingMessage, canReadNotice(notice, reference: reference) else { throw CancellationError() }
        let post: ChatPost
        if let displayed { post = displayed }
        else {
            let resolved = try await resolveNotice(notice, reference: reference)
            guard location == generation, thread == threadGeneration, keys == encryptionGeneration,
                  account == accountGeneration else { throw CancellationError() }
            guard let resolved else {
                throw ChatTransferError(interfaceKey: reference.kind == .reply ? "This reply is no longer available." : "This thread is no longer available.")
            }
            post = resolved
        }
        func isCurrent() -> Bool {
            guard !Task.isCancelled, !isEditingMessage, account == accountGeneration, canReadNotice(notice, reference: reference),
                  canDisplayNoticeSource(post, reference: reference) else { return false }
            guard let loaded = loadedNoticeTarget(reference) else { return true }
            return ChatMessageEditBaseline(post).matchesIdentity(loaded) && !loaded.hasDeletedSource(in: deletedPostIDs)
        }
        guard isCurrent() else { throw CancellationError() }
        if reference.kind == .poll || (reference.kind == .pin && post.type == "vote") {
            navigateToMessage(channelID: reference.channelID, postID: reference.postID, threadID: reference.threadID)
            return
        }

        guard let api = client else { throw CancellationError() }
        let parentID = post.isReply ? post.thread_id : nil
        let revision = canonicalReadKeys[post.id], parentRevision = parentID.flatMap { canonicalReadKeys[$0] }
        func canFinish() -> Bool {
            location == generation && thread == threadGeneration && keys == encryptionGeneration
                && revision == canonicalReadKeys[post.id] && parentRevision == parentID.flatMap { canonicalReadKeys[$0] }
                && isCurrent()
        }
        let root: ChatPost
        do {
            let fresh = try await api.exactContextPost(channelID: reference.channelID, postID: post.id,
                                                       requiresRoot: !post.isReply, threadID: parentID)
            guard canFinish() else { throw CancellationError() }
            guard let fresh, ChatMessageEditBaseline(post).matchesIdentity(fresh),
                  !fresh.hasDeletedSource(in: deletedPostIDs) else {
                throw ChatTransferError(interfaceKey: reference.kind == .pin ? "This message is no longer pinned." : "This message is no longer available.")
            }
            if reference.kind == .pin {
                guard fresh.isPinned else { throw ChatTransferError(interfaceKey: "This message is no longer pinned.") }
                if let parentID {
                    navigateToMessage(channelID: reference.channelID, postID: post.id, threadID: parentID)
                    return
                }
            }
            if let parentID {
                guard let parent = try await api.exactContextPost(channelID: reference.channelID, postID: parentID, requiresRoot: true),
                      !parent.hasDeletedSource(in: deletedPostIDs) else {
                    throw ChatTransferError(interfaceKey: "This thread is no longer available.")
                }
                root = parent
            } else { root = fresh }
        } catch {
            guard canFinish() else { throw CancellationError() }
            throw error
        }
        // Once accepted, the destination owns its page read even when the old
        // notice is removed by the thread switch.
        guard canFinish() else { throw CancellationError() }
        await Task { @MainActor in
            guard canFinish() else { return }
            await openThread(root, around: parentID == nil ? nil : post.id)
        }.value
    }

    func openNoticeImage(_ post: ChatPost, notice: ChatPost, reference: ChatNoticeReference, account: Int) {
        guard account == accountGeneration, reference.kind != .poll, canReadNotice(notice, reference: reference), reference.matches(post),
              post.type == "file", post.file_props?.is_image == true,
              let source = selectedCollectionPhoto(post, in: [post]) else { return }
        presentTimelineImage(source, nearby: [source])
    }

    private func resetPollCreationRecovery() {
        pollCreationJournal.deactivate();pollCreationScope = nil
        pendingPollCreations = [:];pollCreationRecoveryError = nil
    }
    private func restorePollCreationRecovery(scope:String?) {
        pollCreationScope = scope
        guard let scope else {
            pendingPollCreations = [:];pollCreationRecoveryError = NativeLocalizedStrings.text("This account could not be identified for poll recovery. New polls are disabled.");return
        }
        do {
            let records = try pollCreationJournal.activate(scope:scope)
            pendingPollCreations = Dictionary(uniqueKeysWithValues:records.map { ($0.channelID,$0) });pollCreationRecoveryError = nil
        } catch { pollCreationRecoveryError = NativeLocalizedStrings.text("Saved poll protection could not be loaded. New polls are disabled. Keep the recovery file and refresh after resolving the storage problem.") }
    }
    func refreshPollCreationRecovery(channelID:Int64) throws {
        guard canCreatePoll,selection == channelID else { throw ChatAPIError.connection }
        restorePollCreationRecovery(scope:pollCreationScope)
        if let failure = pollCreationRecoveryError { throw ChatPollError(failure) }
    }
    private func requirePollCreationRecovery(channelID:Int64) throws {
        if let failure = pollCreationRecoveryError { throw ChatPollError(failure) }
        guard pollCreationScope != nil,pollCreationJournal.accountScope == pollCreationScope,pendingPollCreations[channelID] == nil else {
            throw ChatPollCreationFailure(knownUnsent:true,message:NativeLocalizedStrings.text("A previous poll attempt needs review. Open the poll editor to check its outcome before creating another poll in this conversation."))
        }
    }
    func reviewPollCreation(channelID:Int64) async throws -> NativePollCreationReview {
        guard canCreatePoll,selection == channelID,let api = client else { throw ChatAPIError.connection }
        restorePollCreationRecovery(scope:pollCreationScope)
        guard pollCreationRecoveryError == nil,let record = pendingPollCreations[channelID] else { throw ChatAPIError.invalidResponse }
        let lease = try pollCreationJournal.acquireActionLease(for:record);defer { lease.release() }
        restorePollCreationRecovery(scope:pollCreationScope)
        guard pollCreationRecoveryError == nil,pendingPollCreations[channelID] == record else { throw ChatAPIError.invalidResponse }
        return try await readPollCreationReview(record,api:api)
    }
    private func readPollCreationReview(_ record:ChatPollCreationIntent,api:ChatAPIClient) async throws -> NativePollCreationReview {
        let expected = accountGeneration,owner = currentUserID
        sending = true;defer { if expected == accountGeneration { sending = false } }
        let available = try await api.channels();try checkConversationSession(expected)
        guard canInteract,selection == record.channelID,let owner,
              Set(available.map(\.id)).count == available.count,available.first(where:{ $0.id == record.channelID })?.supportsSnippetReading == true else { throw CancellationError() }
        let posts = try await api.posts(channelID:record.channelID);try checkConversationSession(expected)
        guard canInteract,selection == record.channelID,selectedChannel?.encrypted == false,
              currentUserID == owner,posts.count <= 30,Set(posts.map(\.id)).count == posts.count,
              posts.allSatisfy({ $0.id > 0 && $0.channel_id == record.channelID }) else { throw ChatAPIError.invalidResponse }
        return .init(accountGeneration:expected,record:record,polls:posts.filter { $0.type == "vote" && $0.creator_id == owner && !$0.isReply && ($0.delete_at ?? 0) == 0 }.map(NativePollCreationReview.Item.init).sorted { $0.id < $1.id })
    }
    /// Explicit local acknowledgement only; absence from a bounded page never permits automatic replay.
    func clearReviewedPollCreation(_ reviewed:NativePollCreationReview) async throws {
        let channel = reviewed.record.channelID
        guard canCreatePoll,selection == channel,accountGeneration == reviewed.accountGeneration,let api = client else { throw ChatAPIError.connection }
        restorePollCreationRecovery(scope:pollCreationScope)
        guard pollCreationRecoveryError == nil,pendingPollCreations[channel] == reviewed.record else { throw ChatAPIError.invalidResponse }
        let lease = try pollCreationJournal.acquireActionLease(for:reviewed.record);defer { lease.release() }
        restorePollCreationRecovery(scope:pollCreationScope)
        guard pollCreationRecoveryError == nil,pendingPollCreations[channel] == reviewed.record else { throw ChatAPIError.invalidResponse }
        guard try await readPollCreationReview(reviewed.record,api:api) == reviewed else { throw ChatPollError("The poll evidence changed. Review the latest result before clearing protection.") }
        try pollCreationJournal.remove(reviewed.record);pendingPollCreations[channel] = nil
    }
    private func resolvePollDraft(_ draft: ChatPollDraft, submittedAt: Date, account: Int) async throws -> ChatPollDraft {
        if draft.expires, draft.closingDelay != nil {
            guard let api = client else { throw ChatAPIError.connection }
            let clock = try await api.serverClock()
            try checkConversationSession(account)
            scheduleClock = clock
            return try draft.validated(at: clock.date(now: submittedAt))
        }
        return try draft.validated(at: scheduleNow)
    }

    func createPoll(_ original:ChatPollDraft,attachment:ChatPollAttachment? = nil,submittedAt:Date = Date()) async throws -> ChatPost {
        guard canCreatePoll,let channel = selection,let api = client else { throw ChatPollCreationFailure.unsent(ChatTransferError(interfaceKey:"Wait until the current message is sent and Chat is connected, then create the poll again.")) }
        let expected = connectionGeneration,type = selectedChannel?.type,owner = currentUserID
        let reader = historyViewportToken
        restorePollCreationRecovery(scope:pollCreationScope);try requirePollCreationRecovery(channelID:channel)
        let lease = try pollCreationJournal.acquireActionLease(keys:["create:\(channel)"]);defer { lease.release() }
        restorePollCreationRecovery(scope:pollCreationScope);try requirePollCreationRecovery(channelID:channel)
        let originalScope = pollCreationScope
        sending = true;defer { if expected == connectionGeneration { sending = false } }
        var dispatched = false,acknowledged = false
        var receipt:ChatPollCreationIntent?
        let trace = ChatRequestTrace()
        func check() throws {
            try checkConversationSession(expected)
            guard canInteract,selection == channel,selectedChannel?.supportsSnippetReading == true,selectedChannel?.type == type,
                  canRead(channel),currentUserID == owner,owner != nil else { throw CancellationError() }
            if case .nas? = attachment {
                let own = directory.filter { $0.user_id == owner }
                guard own.count == 1,own[0].type == "human",own[0].human_type == "dsm" else { throw ChatPollError("NAS attachments require a DSM account.") }
            }
        }
        func freshChannel() async throws {
            try check();let available = try await api.channels();try check()
            guard Set(available.map(\.id)).count == available.count,let fresh = available.first(where:{ $0.id == channel }),
                  fresh.supportsSnippetReading,fresh.type == type else { throw ChatPollError("This conversation is no longer available for a poll.") }
        }
        func willDispatch(_ draft: ChatPollDraft) throws {
            _ = try draft.validated(at: scheduleNow)
            try Task.checkCancellation();try check()
            let record = try ChatPollCreationIntent(channelID:channel)
            try pollCreationJournal.remember(record);receipt = record;pendingPollCreations[channel] = record
            try Task.checkCancellation();try check()
            trace.restart();dispatched = true
        }
        do {
            let draft = try await resolvePollDraft(original, submittedAt: submittedAt, account: expected)
            try await freshChannel()
            let received:ChatPost = try await ChatRequestTrace.$current.withValue(trace) {
                if let attachment { return try await api.createPoll(channelID:channel,draft:draft,attachment:attachment,now:scheduleNow,authorize:{ try check() },willDispatch:{ try willDispatch(draft) }) }
                return try await api.createPoll(channelID:channel,draft:draft,now:scheduleNow,willDispatch:{ try willDispatch(draft) })
            }
            acknowledged = true
            try check();guard received.creator_id == owner else { throw ChatAPIError.invalidResponse }
            try await freshChannel()
            let post = try await api.post(channelID:channel,postID:received.id);try check()
            try draft.requireCreated(post,channelID:channel,attachment:attachment)
            guard post.creator_id == owner else { throw ChatAPIError.invalidResponse }
            let key = UUID();canonicalReadKeys[post.id] = key;applyCanonical(post,readKey:key)
            returnToLatestAfterSend(from: reader)
            pollDrafts[channel] = nil;pollAttachments[channel] = nil
            if let receipt {
                do { try pollCreationJournal.remove(receipt);pendingPollCreations[channel] = nil }
                catch { pollCreationRecoveryError = NativeLocalizedStrings.text("The poll was created, but its local protection could not be cleared. Review the outcome before creating another poll.") }
            }
            return post
        } catch {
            let knownUnsent:Bool,neverLeft = dispatched && !acknowledged && trace.neverSent
            if neverLeft { knownUnsent = true }
            else if let failure = error as? ChatPollCreationFailure { knownUnsent = failure.knownUnsent }
            else if let refusal = error as? ChatAPIError,refusal.isDefiniteRefusal,!acknowledged { knownUnsent = true }
            else { knownUnsent = !dispatched }
            if knownUnsent,let receipt {
                do {
                    try pollCreationJournal.removeUndispatched(receipt,originalScope:originalScope)
                    if expected == connectionGeneration,pendingPollCreations[channel] == receipt { pendingPollCreations[channel] = nil }
                } catch { if expected == connectionGeneration { pollCreationRecoveryError = NativeLocalizedStrings.text("The unsent poll's local protection could not be cleared. Refresh recovery state before trying again.") } }
            }
            guard expected == connectionGeneration else { throw CancellationError() }
            if !knownUnsent { throw ChatPollCreationFailure.uncertain }
            if let error = error as? ChatAPIError,case .server = error { throw error }
            throw ChatPollCreationFailure.unsent(neverLeft ? ChatAPIError.connection : error)
        }
    }
    func pollIsOpen(_ poll: ChatPoll?) -> Bool {
        guard let poll, poll.isOpen(at: scheduleNow) else { return false }
        if poll.options.expire_at > 0 {
            refreshMessageControls(at: Date(timeIntervalSince1970: poll.options.expire_at / 1000 - (scheduleClock?.offset ?? 0)))
        }
        return true
    }

    func canManagePoll(_ post: ChatPost) -> Bool {
        canReadPoll(post) && canInteract && selectedConversationIsWritable && canReadMessageActionSource(post) && post.creator_id == currentUserID
            && post.props?.vote?.isOpen(at: scheduleNow) == true
    }

    /// A transport failure can follow a committed write. The caller must read back the exact poll
    /// and verify the requested change before publishing it. Never resend the mutation here.
    private func sendPollChange(_ progress: inout PollChangeProgress, _ send: @MainActor () async throws -> Void) async throws {
        do {
            try await Self.dispatching(&progress.dispatched, send)
            progress.answered = true
        } catch let error as ChatAPIError {
            guard progress.dispatched, error.mayHaveAppliedMutation else { throw error }
        }
    }
    private struct PollChangeProgress { var dispatched = false, answered = false }

    /// The reason the person sees: refused, not sent, or unknown.
    private func pollChangeFailure(_ error: Error, _ post: ChatPost, account: Int, _ progress: PollChangeProgress, unsent: String, lost: String) -> Error {
        guard account == connectionGeneration, connected, !Task.isCancelled else { return error }
        guard progress.dispatched else {
            return error is ChatPollError || Self.refusalMessage(error) != nil ? error : ChatPollError(NativeLocalizedStrings.text(unsent))
        }
        // The server accepted the change. Only its result is not shown, because another conversation is open.
        if progress.answered, !canReadPoll(post) { return CancellationError() }
        // A refused read after the change says nothing about the change.
        return canReadPoll(post) && !(error is CancellationError) && Self.refusalMessage(error) == nil ? error : ChatPollError(NativeLocalizedStrings.text(lost))
    }

    func deletePoll(_ reviewed: ChatPost, account: Int) async throws {
        let expected = connectionGeneration
        var progress = PollChangeProgress()
        do {
            try await performPollDeletion(reviewed, account: account, progress: &progress)
            settleNotice(about: .deletion(reviewed.id))
        }
        catch {
            throw pollChangeFailure(error, reviewed, account: expected, progress, unsent: "The poll was not deleted. Try again.",
                                    lost: "Poll deletion could not be confirmed. Refresh the conversation before trying again.")
        }
    }

    private func performPollDeletion(_ reviewed: ChatPost, account: Int, progress: inout PollChangeProgress) async throws {
        guard account == accountGeneration, canManagePoll(reviewed), !pendingMessageActions.contains(reviewed.id),
              let api = client else { throw ChatAPIError.connection }
        let navigation = generation
        let thread = reviewed.isReply ? reviewed.thread_id : nil
        let identity = ChatMessageEditBaseline(reviewed)
        func readPoll() async throws -> ChatPost? {
            try await api.exactContextPost(channelID: reviewed.channel_id, postID: reviewed.id, requiresRoot: thread == nil, threadID: thread)
        }
        pendingMessageActions.insert(reviewed.id)
        defer { if account == accountGeneration { pendingMessageActions.remove(reviewed.id) } }
        let revision = canonicalReadKeys[reviewed.id]
        let fresh = try await readPoll()
        try checkConversationSession(account)
        guard generation == navigation else { throw CancellationError() }
        guard canonicalReadKeys[reviewed.id] == revision, let fresh,
              identity.matchesIdentity(fresh), reviewed.message.utf8.elementsEqual(fresh.message.utf8), canManagePoll(fresh) else {
            throw ChatPollError(NativeLocalizedStrings.text("This poll changed or closed. Refresh it before deleting it."))
        }
        try await sendPollChange(&progress) { try await api.deletePoll(postID: fresh.id) }
        try checkConversationSession(account)
        if deletedPostIDs.contains(reviewed.id) { return }
        guard canReadMessageActionSource(reviewed) else { throw CancellationError() }
        let after = try await readPoll()
        try checkConversationSession(account)
        if deletedPostIDs.contains(reviewed.id) { return }
        guard canReadMessageActionSource(reviewed) else { throw CancellationError() }
        if let after {
            guard identity.matchesIdentity(after), (after.delete_at ?? 0) > 0 || after.isDeletedPoll else {
                throw ChatPollError(NativeLocalizedStrings.text("Poll deletion could not be confirmed. Refresh the conversation before trying again."))
            }
            if after.isDeletedPoll, (after.delete_at ?? 0) == 0 {
                applyDeletedPoll(after)
                return
            }
        }
        applyPostDeletion(postID: reviewed.id, channelID: reviewed.channel_id, rootID: thread)
    }

    private func applyDeletedPoll(_ post: ChatPost) {
        guard let displayed = readerPost(for: post) else {
            collectionChanges.send(.init(accountGeneration: accountGeneration, channelID: post.channel_id,
                                         postID: post.id, state: .updated(post)))
            return
        }
        guard !displayed.isDeletedPoll, ChatMessageEditBaseline(displayed).matchesIdentity(post) else { return }
        let key = UUID()
        canonicalReadKeys[post.id] = key
        applyCanonical(post, readKey: key)
    }

    func pollDetails(_ post:ChatPost) async throws -> ChatPollDetails {
        guard canReadPoll(post) else { throw ChatPollError.unavailable }
        guard let api = client else { throw ChatAPIError.connection }
        let expected = connectionGeneration, navigation = generation
        let revision = canonicalReadKeys[post.id]
        let thread = post.isReply ? post.thread_id : nil
        let current = try await api.exactContextPost(channelID: post.channel_id, postID: post.id, requiresRoot: thread == nil, threadID: thread)
        try checkConversationSession(expected)
        guard navigation == generation else { throw CancellationError() }
        guard let current, ChatMessageEditBaseline(post).matchesIdentity(current) else { throw ChatPollError.unavailable }
        if current.isDeletedPoll {
            if canonicalReadKeys[post.id] == revision { applyDeletedPoll(current) }
            throw ChatPollError.unavailable
        }
        guard canReadPoll(current), let poll = current.props?.vote else { throw ChatPollError.unavailable }
        let choices = try await api.pollChoices(postID:post.id)
        try checkConversationSession(expected)
        guard navigation == generation else { throw CancellationError() }
        guard canReadPoll(current) else { throw ChatPollError.unavailable }
        return ChatPollDetails(post:current,poll:try poll.replacingChoices(choices))
    }
    /// For the editor, which opens on one click. A refresh of the same conversation only means reading again.
    func pollDetailsForEditing(_ post: ChatPost) async throws -> ChatPollDetails {
        let expected = connectionGeneration
        for _ in 0..<4 {
            let visit = generation
            do { return try await pollDetails(post) }
            catch is CancellationError where generation != visit && connectionGeneration == expected && canReadPoll(post) { try Task.checkCancellation() }
        }
        return try await pollDetails(post)
    }
    /// `shown` is the person's selection that a new vote was based on.
    func updatePoll(_ post:ChatPost,action requested:ChatPollAction,submittedAt:Date = Date(),replacing shown:[String]? = nil) async throws -> ChatPollDetails {
        let expected = connectionGeneration
        var progress = PollChangeProgress()
        do { return try await performPollUpdate(post,action:requested,submittedAt:submittedAt,replacing:shown,progress:&progress) }
        catch {
            throw pollChangeFailure(error,post,account:expected,progress,unsent:"The poll was not changed. Try again.",
                                    lost:"Could not confirm this poll change. Refresh before trying again.")
        }
    }
    private func performPollUpdate(_ post:ChatPost,action requested:ChatPollAction,submittedAt:Date,replacing shown:[String]?,progress:inout PollChangeProgress) async throws -> ChatPollDetails {
        guard canInteract,canReadPoll(post),!pendingMessageActions.contains(post.id),let api = client,let me = currentUserID else { throw ChatAPIError.connection }
        let expected = connectionGeneration, navigation = generation
        pendingMessageActions.insert(post.id);defer { if expected == connectionGeneration { pendingMessageActions.remove(post.id) } }
        let action: ChatPollAction
        if case .edit(let draft) = requested {
            action = .edit(try await resolvePollDraft(draft, submittedAt: submittedAt, account: expected))
            guard generation == navigation else { throw CancellationError() }
        } else { action = requested }
        let current = try await pollDetails(post)
        try checkConversationSession(expected)
        guard canInteract,canReadPoll(current.post),current.poll.isOpen(at: scheduleNow) else { throw ChatPollError("This poll has closed. Refresh to see the final results.") }
        guard navigation == generation else { throw CancellationError() }
        switch action {
        case .vote(let ids):
            guard Set(ids).count == ids.count,ids.allSatisfy({ id in current.poll.choices.contains { $0.id == id } }),current.poll.options.multiple || ids.count <= 1 else { throw ChatPollError("Choose an available option.") }
            if let shown,Set(shown) != Set(current.poll.selected(by:me)) { throw NativePollStore.voteChanged }
            try await sendPollChange(&progress) { try await api.votePoll(postID:post.id,choices:ids,connectionID:live?.connectionID) }
        case .addOption(let text):
            let text = text.trimmingCharacters(in:.whitespacesAndNewlines)
            guard current.poll.options.add_option else { throw ChatPollError("This poll does not allow new options.") }
            guard !current.poll.choices.contains(where:{ $0.text == text }) else { throw ChatPollError("That option already exists.") }
            try await sendPollChange(&progress) { try await api.addPollOption(postID:post.id,text:text,connectionID:live?.connectionID) }
        case .close:
            guard current.post.creator_id == me, canManagePoll(current.post) else { throw ChatPollError("Only the poll’s author can close it.") }
            guard current.post.message.utf8.elementsEqual(post.message.utf8) else { throw ChatPollError(NativeLocalizedStrings.text("The poll changed. Refresh before trying again.")) }
            try await sendPollChange(&progress) { try await api.closePoll(postID: post.id) }
        case .edit(let draft):
            guard current.post.creator_id == me, canManagePoll(current.post) else { throw ChatPollError("Only the poll’s author can edit it.") }
            if current.poll.totalSelections > 0,case .edit(let submitted) = requested {
                // The question is not sent. Older ones can have several lines, which `draft` has joined.
                guard submitted.question == current.post.message,draft.multiple == current.poll.options.multiple,draft.anonymous == current.poll.options.anonymous,
                      draft.choices.map(\.serverID) == current.poll.choices.map({ Optional($0.id) }),draft.choices.map(\.text) == current.poll.choices.map(\.text) else { throw ChatPollError("Votes have arrived. Refresh before editing; only the closing time and new-option setting can change now.") }
            }
            try await sendPollChange(&progress) {
                try await api.editPoll(postID: post.id, channelID: post.channel_id, draft: draft, full: current.poll.totalSelections == 0, now: scheduleNow)
            }
        }
        try checkConversationSession(expected)
        guard canReadPoll(post) else { throw CancellationError() }
        // Another vote, the server's own echo or a reconnect can overtake this read. Only the read is repeated.
        var latest: ChatPollDetails?, readRevision: UUID?
        for _ in 0..<5 {
            let visit = generation
            readRevision = canonicalReadKeys[post.id]
            do { latest = try await pollDetails(post) }
            catch is CancellationError where generation != visit && canReadPoll(post) { try checkConversationSession(expected); continue }
            try checkConversationSession(expected)
            if canonicalReadKeys[post.id] == readRevision { break }
        }
        guard let updated = latest else { throw ChatAPIError.invalidResponse }
        switch action {
        case .vote(let ids):guard Set(updated.poll.selected(by:me)) == Set(ids) else { throw ChatAPIError.invalidResponse }
        case .addOption(let text):guard updated.poll.choices.contains(where:{ $0.text == text.trimmingCharacters(in:.whitespacesAndNewlines) }) else { throw ChatAPIError.invalidResponse }
        case .close:
            guard updated.poll.state == "close", updated.post.message.utf8.elementsEqual(current.post.message.utf8) else { throw ChatAPIError.invalidResponse }
        case .edit(let value):
            guard updated.poll.options.add_option == value.allowAdd,abs(updated.poll.options.expire_at-value.options.expire_at) < 1000 else { throw ChatAPIError.invalidResponse }
            if current.poll.totalSelections == 0 {
                guard updated.post.message == value.question,updated.poll.choices.map(\.text) == value.choices.map(\.text),updated.poll.options.multiple == value.multiple,updated.poll.options.anonymous == value.anonymous else { throw ChatAPIError.invalidResponse }
            }
        }
        if case .close = action { settleNotice(about: .pollClosing(post.id)) }
        // A newer update that is still being read shows itself.
        if canonicalReadKeys[post.id] == readRevision { let key = UUID();canonicalReadKeys[post.id] = key;applyCanonical(updated.post,readKey:key) }
        return updated
    }

    func conversationFiles(channelID: Int64, query: String, offset: Int, options: ChatLibraryFileOptions) async throws -> ChatSearchPage {
        guard canBrowsePinsAndFiles(channelID), let api = client else { throw ChatAPIError.unsupportedAPI }
        let epoch = connectionGeneration
        // The server holds only encrypted names here, so it cannot search, sort or filter by them.
        let sealed = channels.first { $0.id == channelID }?.encrypted == true
        let page = try await api.conversationFiles(channelID: channelID, query: sealed ? "" : query, offset: offset, options: sealed ? .init() : options)
        try Task.checkCancellation(); try checkConversationSession(epoch)
        guard canBrowsePinsAndFiles(channelID) else { throw CancellationError() }
        let scoped = page.search_results.filter { $0.id > 0 && $0.channel_id == channelID }
        let position = ChatSearchPagePosition(start: offset, returned: page.search_results.count, total: page.total)
        reconcileResultAttachments(ReadableMessageSearchPage(scopedPosts: scoped, position: position, knownDeletedIDs: deletedPostIDs))
        return page
    }

    func pinnedThreadRoot(_ pin: ChatPost) async throws -> ChatPost? {
        guard let api = client, pin.isPinned, !pin.isReply, !isEditingMessage,
              selection == pin.channel_id, canBrowsePinsAndFiles(pin.channel_id) else { throw CancellationError() }
        let account = connectionGeneration, navigation = generation, thread = nativeThreadViewportToken, openThread = threadRoot?.id
        let key = beginHistoryRead()
        defer { historyReadUpdates[key] = nil }
        let priorRead = canonicalReadKeys[pin.id]
        let snapshot = try await api.exactContextPost(channelID: pin.channel_id, postID: pin.id, requiresRoot: true)
        try checkConversationSession(account)
        guard generation == navigation, nativeThreadViewportToken == thread, threadRoot?.id == openThread,
              selection == pin.channel_id, canBrowsePinsAndFiles(pin.channel_id), !isEditingMessage else { throw CancellationError() }
        let update = historyReadUpdates[key]?[pin.id]
        guard update != nil || canonicalReadKeys[pin.id] == priorRead else { throw CancellationError() }
        guard let root = update ?? snapshot, root.channel_id == pin.channel_id,
              !root.isReply, !root.hasDeletedSource(in: deletedPostIDs), root.isPinned else { return nil }
        return root
    }

    func pinnedMessages(channelID:Int64,query:String,offset:Int,sort:ChatPinSort = .pinned) async throws -> ChatSearchPage {
        guard canBrowsePinsAndFiles(channelID),let api = client else { throw ChatAPIError.unsupportedAPI }
        let sealed = channels.first { $0.id == channelID }?.encrypted == true
        let expected = connectionGeneration
        try checkConversationSession(expected)
        let page = try await api.pinnedMessages(channelID:channelID,query:sealed ? "" : query,offset:offset,sort:sort)
        try checkConversationSession(expected)
        guard canBrowsePinsAndFiles(channelID) else { throw CancellationError() }
        return page
    }

    /// Publish only an authoritative readback; a successful write alone does not prove the flag changed.
    @discardableResult func setBookmark(_ post: ChatPost, enabled: Bool) async -> Bool {
        guard canAct(on:post), let api = client else { return false }
        let expected = connectionGeneration
        pendingMessageActions.insert(post.id); error = nil
        defer { if connectionGeneration == expected { pendingMessageActions.remove(post.id) } }
        var dispatched = false
        do {
            do {
                try await Self.dispatching(&dispatched) { try await api.setBookmark(postID:post.id,enabled:enabled) }
            } catch let failure as ChatAPIError where dispatched && failure.mayHaveAppliedMutation {
                // The star may already have changed. Read its current state without sending the write again.
            }
            try await confirmMessageChange(post, using: api, generation: expected, onlyUpdatingLoadedRows: true) { $0.is_star == enabled }
            return true
        } catch {
            guard connectionGeneration == expected else { return false }
            self.error = post.hasDeletedSource(in: deletedPostIDs) ? NativeLocalizedStrings.text("Message no longer available")
                : dispatched ? "Could not confirm the saved-message change. Refresh before trying again." : Self.unchangedMessage(error)
            return false
        }
    }

    private func confirmMessageChange(_ source: ChatPost, using api: ChatAPIClient, generation: Int, onlyUpdatingLoadedRows: Bool = false,
                                         matches: (ChatPost) -> Bool) async throws {
        try await withCurrentMessage(source, using: api, generation: generation) { updated, key in
            guard matches(updated) else { throw ChatAPIError.invalidResponse }
            applyCanonical(updated, readKey: key, onlyUpdatingLoadedRows: onlyUpdatingLoadedRows)
        }
    }

    private func withCurrentMessage(_ source: ChatPost, using api: ChatAPIClient, generation: Int,
                                    perform: (ChatPost, UUID) throws -> Void) async throws {
        // Socket updates can supersede the read after the write. Read again without repeating the mutation.
        for _ in 0..<5 {
            try checkConversationSession(generation)
            guard canReadMessageActionSource(source) else { throw ChatAPIError.invalidResponse }
            let key = UUID()
            canonicalReadKeys[source.id] = key
            let updated = try await api.post(channelID: source.channel_id, postID: source.id,
                                             threadID: source.isReply ? source.thread_id : nil)
            try checkConversationSession(generation)
            guard canReadMessageActionSource(source) else { throw ChatAPIError.invalidResponse }
            guard canonicalReadKeys[source.id] == key else { continue }
            guard updated.isReply == source.isReply, !source.isReply || updated.thread_id == source.thread_id else {
                throw ChatAPIError.invalidResponse
            }
            if (updated.delete_at ?? 0) > 0 {
                applyCanonical(updated, readKey: key)
                throw ChatAPIError.invalidResponse
            }
            guard canReadMessageActionSource(updated) else { throw ChatAPIError.invalidResponse }
            try perform(updated, key)
            return
        }
        throw ChatAPIError.invalidResponse
    }

    func toggleThumbsUp(_ post: ChatPost) async {
        await toggleReaction(post, kind: .thumbsUp)
    }

    func toggleReaction(_ post: ChatPost, kind: ChatReactionKind) async {
        await toggleNamedReaction(post, name: kind.rawValue)
    }
    private func toggleNamedReaction(_ post: ChatPost, name: String) async {
        guard ChatReactionKind(rawValue: name) != nil else { return }
        guard canChange(post), let id = currentUserID, let api = client else {
            // The emoji list stays open while the connection is interrupted.
            if connected, liveStatus != .live {
                reportOutcome(NativeLocalizedStrings.text("Your reaction was not changed because the connection was interrupted. Try again when you are connected."), in: post.channel_id, about: .reaction(post.id, name))
            }
            return
        }
        let enabled = !(post.reactions ?? []).contains { $0.sticker_name == name && $0.user_ids.contains(id) }
        if enabled, let kind = ChatReactionKind(rawValue: name) { emojiPreferences.record(kind) }
        let expected = connectionGeneration
        pendingMessageActions.insert(post.id)
        error = nil
        defer { if expected == connectionGeneration { pendingMessageActions.remove(post.id) } }
        var dispatched = false
        do {
            do {
                try await Self.dispatching(&dispatched) { try await api.setReaction(postID: post.id, stickerName: name, enabled: enabled) }
            } catch let failure as ChatAPIError where dispatched && failure.mayHaveAppliedMutation {
                // The server may already have added or removed this participant.
            }
            try await withCurrentMessage(post, using: api, generation: expected) { updated, key in
                applyCanonical(updated, readKey: key, onlyUpdatingLoadedRows: true)
                let ownsReaction = updated.reactions?.contains { $0.sticker_name == name && $0.user_ids.contains(id) } == true
                guard canViewReactionDetails(updated), ownsReaction == enabled else { throw ChatAPIError.invalidResponse }
            }
            settleNotice(about: .reaction(post.id, name))
        } catch {
            guard expected == connectionGeneration else { return }
            self.error = post.hasDeletedSource(in: deletedPostIDs) ? NativeLocalizedStrings.text("Message no longer available")
                : dispatched ? "Could not confirm this reaction. Refresh the message to see whether it was changed." : Self.unchangedMessage(error)
        }
    }

    private static var interruptedRequest: String { NativeLocalizedStrings.text("The connection was interrupted, so nothing was changed. Try again.") }
    /// For a request that has not left yet. The person is still signed in, so what they filled in stays open.
    private func checkCanInteract() throws { guard canInteract else { throw ChatTransferError(message: Self.interruptedRequest) } }
    private func checkConversationSession(_ expected: Int) throws {
        try Task.checkCancellation()
        guard expected == connectionGeneration, connected else { throw CancellationError() }
    }

    func sidebarUser(_ channel:ChatChannel) -> ChatUser? {
        if channel.type == "synobot" { return directoryUser(currentUserID) }
        guard channel.type == "anonymous",let members = channelMemberIDs[channel.id] else { return nil }
        let peers = members.filter { $0 != currentUserID }
        guard peers.count == 1 else { return nil };return usersByID[peers[0]]
    }
    var directConversationTitleUser: ChatUser? {
        guard let owner = currentUserID, let channel = selectedChannel, channel.type == "anonymous",
              canListMembers(channel), (channel.total_member_count ?? 2) <= 2,
              let members = channelMemberIDs[channel.id], members.count == 2, members.contains(owner),
              let peer = sidebarUser(channel), peer.canViewProfile else { return nil }
        return peer
    }

    var groupConversationTitleUsers: [ChatUser] {
        guard let owner = currentUserID, let channel = selectedChannel, channel.type == "anonymous",
              canListMembers(channel), let members = channelMemberIDs[channel.id], members.count > 2,
              members.contains(owner) else { return [] }
        var remaining = Set(members)
        return directory.filter { remaining.remove($0.user_id) != nil }.sorted { lhs, rhs in
            if lhs.user_id == owner { return false }
            if rhs.user_id == owner { return true }
            let order = (names[lhs.user_id] ?? displayName(lhs)).localizedStandardCompare(names[rhs.user_id] ?? displayName(rhs))
            return order == .orderedSame ? lhs.user_id < rhs.user_id : order == .orderedAscending
        }
    }

    func canContactFromProfile(_ user: ChatUser) -> Bool {
        guard connected, let owner = currentUserID else { return false }
        return user.user_id != owner && user.canStartConversation && channelPermissions?.allows("channel_anonymous") == true
    }

    func openProfileConversation(userID:Int64) async throws {
        guard !isEditingMessage else { throw ChatTransferError(interfaceKey:"Finish editing the current message before opening a conversation.") }
        guard let person = directory.first(where: { $0.user_id == userID }), canContactFromProfile(person) else { throw ChatTransferError(interfaceKey: "Your account cannot start conversations.") }
        let expected = connectionGeneration, origin = selection, root = threadRoot?.id
        let reviewed = try await loadQuickSwitcher()
        try checkConversationSession(expected)
        guard reviewed.canStartConversations else { throw ChatTransferError(interfaceKey: "Your account cannot start conversations.") }
        guard origin == selection, root == threadRoot?.id, !isEditingMessage else { throw CancellationError() }
        guard let fresh = reviewed.users.first(where: { $0.user_id == userID }), fresh.canStartConversation, fresh.username == person.username, fresh.nickname == person.nickname else { throw ChatTransferError(interfaceKey: "This profile changed. Refresh it before opening a conversation.") }
        try await startConversation(with: [userID], reviewed: reviewed, requiresStartPermission: true)
        try checkConversationSession(expected)
        profileConversationRoute = UUID()
    }
    private func scheduleProfileRefresh() {
        exactMentions = nil
        mentionDirectoryRevision = UUID()
        profileRefreshID = UUID()
        profileRefreshTask?.cancel()
        profileRefreshTask = Task { [weak self] in
            do { try await Task.sleep(nanoseconds:150_000_000);try Task.checkCancellation();try await self?.refreshUserProfiles() }
            catch { self?.retryProfileRefresh(after: error) }
        }
    }
    /// Names and new colleagues come only from this read. Without live updates the next connection repeats it.
    private func retryProfileRefresh(after error: Error, round: Int = 0) {
        guard !(error is CancellationError), !Task.isCancelled, (error as? ChatAPIError)?.isExpiredSession != true, connected, liveStatus == .live, !memberReadRetryDelays.isEmpty else { return }
        let failed = profileRefreshID, key = UUID(), delay = memberReadRetryDelays[min(round, memberReadRetryDelays.count - 1)]
        eventTasks[key] = Task { [weak self] in
            defer { self?.eventTasks[key] = nil }
            do { try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) } catch { return }
            // Another read may have started since.
            guard let self, self.profileRefreshID == failed else { return }
            do { try await self.refreshUserProfiles() } catch { self.retryProfileRefresh(after: error, round: round + 1) }
        }
    }
    func refreshUserProfiles() async throws {
        guard connected,let api = client else { throw ChatAPIError.connection }
        let expected = connectionGeneration,key = UUID();profileRefreshID = key
        let users = try await api.users()
        try checkConversationSession(expected)
        guard profileRefreshID == key else { throw CancellationError() }
        guard users.allSatisfy({ $0.user_id > 0 }),Set(users.map(\.user_id)).count == users.count else { throw ChatAPIError.invalidResponse }
        let previous = encryptionKeyPair,next = users.first(where:{ $0.user_id == currentUserID })?.user_props?.key_pair
        if previous?.public_key != next?.public_key || previous?.private_key_enc != next?.private_key_enc {
            explainKeyChange(from: previous, to: next)
            lockEncryption(keepingText: true)
        }
        publishedProfileReadID = key
        directory = users
        snooze.update(timeZone: users.first { $0.user_id == currentUserID }?.profileTimeZone)
    }

    /// An update event, often caused by this account's own save, replaces a directory read that is
    /// still running. Wait for the newer read instead of treating the interruption as a failure.
    private func confirmUserProfiles() async throws {
        let session = connectionGeneration
        for _ in 0..<3 {
            do { try await refreshUserProfiles(); return }
            catch is CancellationError {
                try checkConversationSession(session)
                await profileRefreshTask?.value
                try checkConversationSession(session)
                if directoryIsCurrent { return }
            }
        }
        throw ChatAPIError.invalidResponse
    }

    private func setMemberIDs(_ ids: [Int64], channelID: Int64, owner: UUID? = nil) {
        memberReadIDs[channelID] = owner
        if channelMemberIDs[channelID] != ids { channelMemberIDs[channelID] = ids }
    }

    private func refreshSidebarMembership(previous: [ChatChannel], api: ChatAPIClient, session: Int) {
        let direct = channels.filter { $0.type == "anonymous" }
        let remaining = Set(direct.map(\.id))
        let old = Dictionary(previous.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for channel in previous where channel.type == "anonymous" && !remaining.contains(channel.id) {
            let id = channel.id
            memberReadIDs[id] = nil
            channelMemberIDs[id] = nil
            channelNames[id] = nil
        }

        var affected = changedMemberships
        for channel in channels {
            if let prior = old[channel.id], prior.total_member_count != channel.total_member_count {
                affected.insert(channel.id)
            }
        }
        changedMemberships.removeAll()
        // Give an open member sheet the latest read after scheduling sidebar lookups.
        defer { if !affected.isEmpty { memberListChanges.send(affected) } }
        var listed: [Int64: [Int64]] = [:]
        if trustsListedMembers { for channel in direct { listed[channel.id] = channel.listedMembers(including: currentUserID) } }
        let changed = listed.filter { channelMemberIDs[$0.key] != $0.value }
        if !changed.isEmpty { affected.formUnion(changed.keys); channelMemberIDs.merge(changed) { $1 } }
        var reads: [ChatChannel] = []
        for channel in direct {
            let id = channel.id
            let missing = channelMemberIDs[id] == nil && channelNames[id] == nil && memberReadIDs[id] == nil
            // The list does not say who can no longer open an encrypted conversation.
            guard affected.contains(id) && (listed[id] == nil || channel.encrypted) || missing else { continue }
            // Keep the last confirmed identity visible while the replacement read is pending.
            reads.append(channel)
        }
        readMembersInBackground(NativeConversationBootstrap.readingOrder(reads), api: api, session: session)
    }

    /// A failed read never replaces names or members that are already known; it is tried again later.
    @discardableResult private func readMembersInBackground(_ ids: [Int64], api: ChatAPIClient, session: Int) -> (id: UUID, requests: [Int64: UUID])? {
        guard !ids.isEmpty else { return nil }
        let requests = Dictionary(ids.map { ($0, UUID()) }, uniquingKeysWith: { first, _ in first })
        memberReadIDs.merge(requests) { $1 }
        let taskID = UUID(), delays = memberReadRetryDelays
        eventTasks[taskID] = Task { [weak self] in
            defer {
                self?.eventTasks[taskID] = nil
                for (id, request) in requests where self?.memberReadIDs[id] == request { self?.memberReadIDs[id] = nil }
            }
            var waiting = ids, round = 0
            while true {
                waiting = await self?.readMembersOnce(waiting, requests: requests, api: api, session: session) ?? []
                guard !waiting.isEmpty, !Task.isCancelled, let delay = delays.isEmpty ? nil : delays[min(round, delays.count - 1)] else { return }
                round += 1
                self?.parkMemberReads(waiting, requests: requests, parked: true)
                let slept: Void? = try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                self?.parkMemberReads(waiting, requests: requests, parked: false)
                guard slept != nil else { return }
            }
        }
        return (taskID, requests)
    }

    private func parkMemberReads(_ ids: [Int64], requests: [Int64: UUID], parked: Bool) {
        for id in ids {
            guard let request = requests[id] else { continue }
            if parked { if memberReadIDs[id] == request { parkedMemberReads[id] = request } }
            else if parkedMemberReads[id] == request { parkedMemberReads[id] = nil }
        }
    }

    /// Ends a read that took over a background read. If it did not finish, the background read goes on.
    private func endMemberRead(_ channel: ChatChannel, request: UUID, replaced: UUID?, finished: Bool, api: ChatAPIClient, session: Int) {
        guard memberReadIDs[channel.id] == request else { return }
        memberReadIDs[channel.id] = nil
        guard !finished, let replaced, channel.type == "anonymous", connectionGeneration == session, canListMembers(channel) else { return }
        // Give the claim back to the attempt that is still waiting, or start one if its turn has passed.
        if parkedMemberReads[channel.id] == replaced { memberReadIDs[channel.id] = replaced }
        else { readMembersInBackground([channel.id], api: api, session: session) }
    }

    /// One pass over the conversations. Returns the ones worth another attempt, those not tried yet first.
    private func readMembersOnce(_ ids: [Int64], requests: [Int64: UUID], api: ChatAPIClient, session: Int) async -> [Int64] {
        var untried = Set(ids), failed: [Int64] = [], refused = false
        func markUnavailable(_ id: Int64) {
            if channelMemberIDs[id] == nil, channelNames[id] == nil { channelNames[id] = "Conversation \(id) (members unavailable)" }
        }
        await NativeMemberReads.forEach(ids) { [self] id in
            guard !Task.isCancelled, connectionGeneration == session else { return false }
            untried.remove(id)
            guard let request = requests[id], memberReadIDs[id] == request, let channel = channels.first(where: { $0.id == id }) else { return true }
            do { _ = try await readMemberIDs(channel, api: api, session: session, request: request) }
            catch {
                guard !Task.isCancelled, connectionGeneration == session, memberReadIDs[id] == request, canListMembers(channel) else { return true }
                markUnavailable(id)
                // Without a connection the remaining reads would only fail as well.
                if case ChatAPIError.connection = error { failed.append(id); return false }
                guard NativeConversationBootstrap.canDeferMemberFailure(error) else {
                    if !refused { showNotice(.init(kind: .access, text: error.localizedDescription)) }
                    refused = true
                    return false
                }
                if case ChatAPIError.server = error { return true }
                failed.append(id)
            }
            return true
        }
        guard !Task.isCancelled, connectionGeneration == session else { return [] }
        if refused { untried.forEach(markUnavailable); return [] }
        return ids.filter(untried.contains) + failed
    }

    /// The list's member array is inferred from the official client. If the server's own answer
    /// for one conversation differs, stop using it and read every conversation instead.
    private func compareListedMembers(_ ids: Set<Int64>, with channel: ChatChannel) {
        guard trustsListedMembers, let listed = channel.listedMembers(including: currentUserID), Set(listed) != ids else { return }
        trustsListedMembers = false
        changedMemberships.formUnion(channels.map(\.id).filter { $0 != channel.id })
        refreshChannels()
    }

    /// The members as far as they are known without asking. `settled` leaves out members that are being read again.
    private func knownMembers(_ channel: ChatChannel, settled: Bool) -> Set<Int64>? {
        if trustsListedMembers, let listed = channel.listedMembers(including: currentUserID) { return Set(listed) }
        if settled, changedMemberships.contains(channel.id) || memberReadIDs[channel.id] != nil { return nil }
        return channelMemberIDs[channel.id].map(Set.init)
    }

    private func readMemberIDs(_ channel: ChatChannel, api: ChatAPIClient, session: Int, request: UUID) async throws -> Set<Int64> {
        func checkCurrent() throws {
            try checkConversationSession(session)
            guard memberReadIDs[channel.id] == request, canListMembers(channel) else { throw CancellationError() }
        }
        try checkCurrent()
        let membership = try await api.membership(channelID: channel.id), values = membership.user_ids
        try checkCurrent()
        if channel.encrypted { memberAccess.update(membership, channelID: channel.id, account: session) }
        let ids = Set(values)
        guard ids.count == values.count, ids.allSatisfy({ $0 > 0 }) else { throw ChatAPIError.invalidResponse }
        if channel.type == "anonymous" {
            setMemberIDs(ids.sorted(), channelID: channel.id, owner: request)
            signInMemberReads?[channel.id] = Date()
            if let current = channels.first(where: { $0.id == channel.id }) { compareListedMembers(ids, with: current) }
        }
        return ids
    }

    /// Soon after sign-in the people in a conversation may not be known yet, but they make its title.
    private func readNotificationMembers(channelID: Int64?, api: ChatAPIClient, session: Int) async {
        guard let channel = channelID.flatMap({ channelsByID[$0] }), channel.type == "anonymous", channel.defaultTitle == nil, channelMemberIDs[channel.id] == nil else { return }
        guard let ids = await NativeNotificationImage.load({ try await api.members(channelID: channel.id) }), connectionGeneration == session,
              channelMemberIDs[channel.id] == nil, canListMembers(channel), Set(ids).count == ids.count, ids.allSatisfy({ $0 > 0 }) else { return }
        setMemberIDs(ids.sorted(), channelID: channel.id)
    }

    func canListMembers(_ channel: ChatChannel) -> Bool {
        connected && !knownClosedChannelIDs.contains(channel.id) && channels.contains {
            $0.id == channel.id && $0.type == channel.type && $0.is_closed != true && $0.is_joined != false
        }
    }

    func conversationMembers(channelID: Int64) async throws -> [ChatConversationMember] {
        guard let api = client, let channel = channels.first(where: { $0.id == channelID }),
              canListMembers(channel) else { throw CancellationError() }
        let session = connectionGeneration
        let request = UUID(), replaced = memberReadIDs[channelID]
        var finished = false
        memberReadIDs[channelID] = request
        defer { endMemberRead(channel, request: request, replaced: replaced, finished: finished, api: api, session: session) }
        let ids = try await readMemberIDs(channel, api: api, session: session, request: request)
        finished = true
        func checkRequest() throws {
            try checkConversationSession(session)
            guard canListMembers(channel), memberReadIDs[channelID] == request else { throw CancellationError() }
        }
        do {
            try await refreshUserProfiles()
        } catch is CancellationError {
            try checkRequest()
            // A simultaneous profile event can replace the directory read without changing these member IDs.
            if publishedProfileReadID != profileRefreshID {
                await profileRefreshTask?.value
                try checkRequest()
                if publishedProfileReadID != profileRefreshID { try await refreshUserProfiles() }
            }
        }
        try checkRequest()
        return try ChatConversationMember.list(ids: ids, directory: directory, format: nameFormat)
    }

    struct MentionScope: Hashable {
        let account: Int
        let channel: Int64
        let root: Int64?
        let thread: UUID?
        let type: String
        let encrypted: Bool
        let encryption: Int
        let keyEnvelope: String?
        let directoryRevision: UUID?
        let memberCount: Int?
        let members: [Int64]?
    }

    func mentionScope(channelID: Int64, rootID: Int64?, includesPeople: Bool = true) -> MentionScope? {
        guard connected, let channel = selectedChannel, channel.id == channelID, channel.is_joined != false, channel.is_closed != true, canRead(channelID),
              rootID == nil || threadRoot?.id == rootID else { return nil }
        return .init(account: accountGeneration, channel: channelID, root: rootID, thread: rootID == nil ? nil : nativeThreadViewportToken,
                     type: channel.type, encrypted: channel.encrypted, encryption: encryptionGeneration,
                     keyEnvelope: channel.channel_key_enc, directoryRevision: includesPeople ? mentionDirectoryRevision : nil,
                     memberCount: channel.total_member_count, members: channelMemberIDs[channelID])
    }

    func mentionChoices(channelID: Int64) async throws -> [ChatMentionChoice] {
        guard let scope = mentionScope(channelID: channelID, rootID: nil) else { throw CancellationError() }
        let (ids, users) = try await conversationMemberDirectory(channelID)
        guard let current = selectedChannel, mentionScope(channelID: channelID, rootID: nil) == scope else { throw CancellationError() }
        refreshMentionNames(users)
        lastMentionMembership = (scope, ids)
        return ChatMentionChoice.choices(in: current, memberIDs: ids, users: users)
    }

    private func mentionDirectory(in channelID: Int64) -> (ChatExactMentions, ChatChannel, Set<Int64>?)? {
        guard let exactMentions, let channel = selectedChannel,
              let scope = mentionScope(channelID: channelID, rootID: nil) else { return nil }
        let members = lastMentionMembership.flatMap { $0.scope == scope ? $0.ids : nil } ?? scope.members.map(Set.init)
        return (exactMentions, channel, members)
    }

    func resolvePastedMentions(in source: String, range: NSRange, caret: Int, channelID: Int64) -> ChatExactMentions.PastedMentions? {
        guard let (index, channel, members) = mentionDirectory(in: channelID) else { return nil }
        return index.resolve(in: source, contextRange: range, caret: caret, channel: channel, memberIDs: members)
    }

    func literalMentionHighlights(in source: String, channelID: Int64,
                                  allowsMultiword: (NSRange, String) -> Bool) -> [NSRange] {
        guard let (index, channel, members) = mentionDirectory(in: channelID) else { return [] }
        return index.literalHighlights(in: source, channel: channel, memberIDs: members, allowsMultiword: allowsMultiword)
    }

    func typedMentions(in source: String, at caret: Int, channelID: Int64) -> [ChatExactMentions.TypedMention] {
        guard let (index, channel, members) = mentionDirectory(in: channelID) else { return [] }
        return index.typed(in: source, at: caret, channel: channel, memberIDs: members)
    }

    private func conversationMemberDirectory(_ channelID: Int64) async throws -> (Set<Int64>, [ChatUser]) {
        guard let api = client else { throw ChatAPIError.connection }
        let expected = connectionGeneration
        try checkConversationSession(expected)
        let ids = Set(try await api.members(channelID: channelID))
        try checkConversationSession(expected)
        let users = try await api.users()
        try checkConversationSession(expected)
        return (ids, users)
    }

    func refreshChannelPermissions() async {
        guard let api = client else { return }
        let expected = connectionGeneration
        // A failed read keeps the last known permissions; each action checks again on the server.
        guard let permissions = try? await api.channelPermissions(), expected == connectionGeneration, !Task.isCancelled else { return }
        channelPermissions = permissions
    }

    @discardableResult func createChannel(name: String, purpose: String, kind: ChatNamedChannelKind,encrypted:Bool = false,opening:Bool = true) async throws -> ChatChannel {
        if encrypted {
            guard kind == .private else { throw ChatTransferError(interfaceKey:"Encrypted channels must be private.") }
            return try await createEncryptedPrivateChannel(name:name,purpose:purpose,opening:opening)
        }
        if opening { try checkNoOpenEdit() }
        guard canInteract, !sending, !channelManagementBusy, let api = client else { throw ChatAPIError.connection }
        let expected = connectionGeneration
        channelManagementBusy = true
        defer { if expected == connectionGeneration { channelManagementBusy = false } }
        let permissions = try await api.channelPermissions()
        try checkConversationSession(expected); try checkCanInteract()
        guard permissions.allows("channel_create"), kind != .public || permissions.allows("channel_public") else {
            throw ChatTransferError(interfaceKey: "Your account cannot create this type of channel.")
        }
        var dispatched = false
        let channel = try await Self.dispatching(&dispatched) { try await api.createNamedChannel(name: name, purpose: purpose, kind: kind,
            checkContinuation: { try self.checkConversationSession(expected) }) }
        try checkConversationSession(expected)
        channels = (channels.filter { $0.id != channel.id } + [channel]).sorted { title($0).localizedCaseInsensitiveCompare(title($1)) == .orderedAscending }
        if opening { if selection == channel.id { loadSelection() } else { selection = channel.id } }
        return channel
    }

    private func channelForMembershipChange(_ id: Int64, action: String) async throws -> (ChatAPIClient, ChatChannel, Int) {
        guard canInteract, !sending, currentUserID != nil, let api = client else { throw ChatAPIError.connection }
        let expected = connectionGeneration
        let permissions = try await api.channelPermissions()
        try checkConversationSession(expected)
        let available = try await api.channels()
        try checkConversationSession(expected)
        guard available.allSatisfy({ $0.id > 0 }),Set(available.map(\.id)).count == available.count else { throw ChatAPIError.invalidResponse }
        try checkCanInteract()
        guard permissions.allows(action), let channel = available.first(where: { $0.id == id }),
              (action == "channel_kick" ? channel.supportsMemberRemoval : channel.supportsMemberInvitation) else {
            throw ChatTransferError(interfaceKey: "This channel does not allow that membership change.")
        }
        guard action != "channel_invite" || channel.id != 1, action != "channel_kick" || channel.type == "private" else {
            throw ChatTransferError(interfaceKey: "This channel does not support that membership change.")
        }
        return (api, channel, expected)
    }

    private func readInvitationSnapshot(channelID:Int64,expected:Int,keyEpoch:Int) async throws -> ChatChannelInvitationSnapshot {
        let (api,channel,_) = try await channelForMembershipChange(channelID,action:"channel_invite")
        try checkConversationSession(expected)
        guard let owner = currentUserID else { throw ChatAPIError.connection }
        let ids = try await api.members(channelID:channelID);try checkConversationSession(expected)
        guard ids.allSatisfy({ $0 > 0 }),Set(ids).count == ids.count,ids.contains(owner) else { throw ChatAPIError.invalidResponse }
        let users = try await api.users();try checkConversationSession(expected)
        guard users.allSatisfy({ $0.user_id > 0 }),Set(users.map(\.user_id)).count == users.count,users.contains(where:{ $0.user_id == owner }) else { throw ChatAPIError.invalidResponse }
        var ownerKeys:ChatEncryptionOwnerState?
        if channel.encrypted {
            guard encryptionUnlocked,keyEpoch == encryptionGeneration,canRead(channelID),let cached = encryptionKeyPair,
                  let listed = users.first(where:{ $0.user_id == owner })?.user_props?.key_pair else { throw ChatCryptoError.invalidKey }
            let strict = try await api.encryptionOwnerState(userID:owner);try checkConversationSession(expected)
            guard strict.isInitialized,encryption.matchesUnlockedPublicKey(strict.pair.public_key),strict == ChatEncryptionOwnerState(userID:owner,pair:cached),strict == ChatEncryptionOwnerState(userID:owner,pair:listed),
                  keyEpoch == encryptionGeneration,encryptionUnlocked else { throw ChatTransferError(interfaceKey:"Your encryption keys changed. Refresh the account and unlock this channel again.") }
            _ = try encryption.key(for:channel);ownerKeys = strict
        }
        try checkCanInteract()
        return .init(channel:channel,users:users,members:Set(ids),ownerID:owner,ownerKeys:ownerKeys,accountGeneration:expected,keyGeneration:keyEpoch)
    }
    func invitationSnapshot(channelID:Int64) async throws -> ChatChannelInvitationSnapshot {
        let epoch = accountGeneration,keyEpoch = encryptionGeneration
        try refreshInvitationRecovery(expectedGeneration:epoch)
        guard !channelManagementBusy else { throw ChatAPIError.connection }
        channelManagementBusy = true;defer { if epoch == accountGeneration { channelManagementBusy = false } }
        return try await readInvitationSnapshot(channelID:channelID,expected:epoch,keyEpoch:keyEpoch)
    }
    func inviteMembers(_ ids:Set<Int64>,channelID:Int64,reviewed:ChatChannelInvitationSnapshot? = nil) async throws {
        let epoch = accountGeneration,keyEpoch = encryptionGeneration,origin = selection
        try refreshInvitationRecovery(expectedGeneration:epoch)
        guard !channelManagementBusy,let api = client else { throw ChatAPIError.connection }
        guard pendingInvitations[channelID] == nil else { throw ChatChannelInvitationFailure(uncertain:true,message:NativeLocalizedStrings.text("A previous invitation is unconfirmed. Review it in Pending actions before adding people again.")) }
        if let reviewed { guard reviewed.accountGeneration == epoch,reviewed.ownerID == currentUserID,reviewed.channel.id == channelID else { throw ChatAPIError.connection } }
        channelManagementBusy = true;defer { if epoch == accountGeneration { channelManagementBusy = false } }
        var fresh = try await readInvitationSnapshot(channelID:channelID,expected:epoch,keyEpoch:keyEpoch)
        let baseline = reviewed ?? fresh
        func validate(_ current:ChatChannelInvitationSnapshot) throws {
            try checkConversationSession(epoch)
            guard origin == selection,canInteract,!sending,baseline.channel.sameInvitationScope(as:current.channel),
                  !ids.isEmpty,ids.allSatisfy({ $0 > 0 }),!ids.contains(current.ownerID),ids.isDisjoint(with:baseline.members),ids.isDisjoint(with:current.members) else {
                throw ChatTransferError(interfaceKey:"The channel or member list changed. Refresh and review the people again.")
            }
            for id in ids {
                guard let previous = baseline.users.first(where:{ $0.user_id == id }),let person = current.users.first(where:{ $0.user_id == id }),
                      previous.canStartConversation,person.canStartConversation,previous.username == person.username,previous.nickname == person.nickname else {
                    throw ChatTransferError(interfaceKey:"A selected person changed or is no longer available. Refresh and review the selection.")
                }
            }
            if current.channel.encrypted {
                guard keyEpoch == encryptionGeneration,baseline.keyGeneration == keyEpoch,baseline.ownerKeys == current.ownerKeys,encryptionUnlocked else { throw CancellationError() }
            }
        }
        try validate(fresh)
        let plan:ChatEncryptedChannelInvitation?
        if fresh.channel.encrypted {
            plan = try ChatEncryptedChannelInvitation(channel:fresh.channel,recipients:baseline.users.filter { ids.contains($0.user_id) },encryption:encryption)
            try plan?.validate(channel:fresh.channel,users:fresh.users)
            fresh = try await readInvitationSnapshot(channelID:channelID,expected:epoch,keyEpoch:keyEpoch)
            try validate(fresh);try plan?.validate(channel:fresh.channel,users:fresh.users)
        } else { plan = nil }
        let receipt = try ChatChannelInvitationIntent(channel:fresh.channel,members:ids),scope = invitationJournal.accountScope
        var saved = false,dispatched = false
        do {
            do { try invitationJournal.remember(receipt);saved = true;pendingInvitations[channelID] = receipt }
            catch { invitationRecoveryError = NativeLocalizedStrings.text("The invitation was not sent because its recovery record could not be saved. Repair storage and refresh saved state.");throw error }
            try validate(fresh)
            do {
                try await Self.dispatching(&dispatched) {
                    if let plan { try await api.inviteEncryptedChannelMembers(plan,channel:fresh.channel,users:fresh.users) }
                    else { try await api.inviteChannelMembers(ids,channel:fresh.channel) }
                }
            } catch let refusal as ChatAPIError where !dispatched && refusal.isDefiniteRefusal && ids.count > 1 {
                // The server may have added some of the people before it refused.
                dispatched = true
                if Set(try await api.members(channelID:channelID)).isDisjoint(with:ids) { dispatched = false }
                throw refusal
            }
            try checkConversationSession(epoch)
            let updated = try await api.members(channelID:channelID);try checkConversationSession(epoch)
            guard Set(updated).count == updated.count,updated.allSatisfy({ $0 > 0 }),ids.isSubset(of:Set(updated)),updated.contains(fresh.ownerID) else { throw ChatAPIError.invalidResponse }
            let available = try await api.channels();try checkConversationSession(epoch)
            guard receipt.matchesExactly(available) else { throw ChatAPIError.invalidResponse }
            do { try invitationJournal.remove(receipt);pendingInvitations.removeValue(forKey:channelID) }
            catch { invitationRecoveryError = NativeLocalizedStrings.text("Membership was confirmed, but its saved warning could not be cleared. Repair storage and refresh saved state; do not repeat the invitation automatically.") }
            if keyEpoch == encryptionGeneration { directory = fresh.users }
        } catch {
            if saved && !dispatched {
                do { try invitationJournal.removeUndispatched(receipt,originalScope:scope);if epoch == accountGeneration { pendingInvitations.removeValue(forKey:channelID) } }
                catch { if epoch == accountGeneration { invitationRecoveryError = NativeLocalizedStrings.text("An unsent invitation record could not be cleared. Repair storage and refresh saved state.") } }
            }
            guard epoch == accountGeneration else { throw CancellationError() }
            if dispatched { ChatLog.unconfirmed(error) }
            if dispatched { throw ChatChannelInvitationFailure(uncertain:true,message:NativeLocalizedStrings.text("Membership could not be confirmed. The invitation is saved across restarts. Use Pending actions to check status; it will not be sent again automatically.")) }
            throw error
        }
    }

    /// Finds people whose saved key no longer opens an encrypted conversation.
    func refreshMemberAccess(channelID: Int64) async {
        guard let api = client, let channel = channels.first(where: { $0.id == channelID }), channel.encrypted, canListMembers(channel) else { return }
        let epoch = connectionGeneration
        guard let membership = try? await api.membership(channelID: channelID), epoch == connectionGeneration, !Task.isCancelled else { return }
        memberAccess.update(membership, channelID: channelID, account: epoch)
    }
    func canRestoreAccess(for person: ChatUser, channel: ChatChannel) -> Bool {
        canInteract && !sending && !channelManagementBusy && encryptionUnlocked && channel.supportsAccessRecovery && canRead(channel.id)
            && person.user_id != currentUserID && membersWithoutAccess(channel.id).contains(person.user_id)
            && !accessRecoveryUnconfirmed(person.user_id, channelID: channel.id) && ChatEncryptedChannelInvitation.hasUsablePublicKey(person)
    }
    /// Seals this conversation's existing key for one member's current public key.
    /// Sends one request. A lost reply is settled by reading the member list, never by sending again.
    func restoreAccess(for person: ChatUser, channelID: Int64) async throws {
        let epoch = accountGeneration, keyEpoch = encryptionGeneration
        guard let api = client, let owner = currentUserID, let pair = encryptionKeyPair,
              let reviewed = channels.first(where: { $0.id == channelID }), canRestoreAccess(for: person, channel: reviewed) else { throw ChatAPIError.connection }
        channelManagementBusy = true
        defer { if epoch == accountGeneration { channelManagementBusy = false } }
        let available = try await api.channels(); try checkConversationSession(epoch)
        let matches = available.filter { $0.id == channelID }
        guard matches.count == 1, let channel = matches.first, channel.type == reviewed.type, channel.supportsAccessRecovery,
              channel.channel_key_enc == reviewed.channel_key_enc else { throw ChatTransferError(interfaceKey: "This conversation changed or is no longer available.") }
        let membership = try await api.membership(channelID: channelID); try checkConversationSession(epoch)
        memberAccess.update(membership, channelID: channelID, account: epoch)
        guard membership.user_ids.contains(owner), membership.user_ids.contains(person.user_id) else { throw ChatTransferError(interfaceKey: "This person is no longer in the conversation. Refresh the member list.") }
        guard membership.withoutAccess.contains(person.user_id) else { throw ChatTransferError(interfaceKey: "This person can already open the conversation. Nothing was sent.") }
        let people = try await api.users(); try checkConversationSession(epoch)
        let current = people.filter { $0.user_id == person.user_id }
        guard current.count == 1, let recipient = current.first, recipient.canStartConversation, recipient.username == person.username, recipient.nickname == person.nickname else {
            throw ChatTransferError(interfaceKey: "This person changed or is no longer available. Refresh the member list.")
        }
        let strict = try await api.encryptionOwnerState(userID: owner); try checkConversationSession(epoch)
        guard strict.isInitialized, strict == ChatEncryptionOwnerState(userID: owner, pair: pair), encryption.matchesUnlockedPublicKey(strict.pair.public_key) else {
            throw ChatTransferError(interfaceKey: "Your encryption keys changed. Refresh the account and unlock this channel again.")
        }
        try checkCanInteract()
        guard !sending, encryptionUnlocked, keyEpoch == encryptionGeneration else { throw CancellationError() }
        let envelope = try ChatContentCrypto.wrapChannelKey(encryption.key(for: channel), publicKey: ChatEncryptedChannelInvitation.publicKey(recipient))
        try await memberAccess.restore(userID: person.user_id, channelID: channelID, account: epoch,
            dispatch: { try await api.rescueMember(userID: person.user_id, channel: channel, envelope: envelope) },
            read: { try await api.membership(channelID: channelID) },
            check: { [self] in try checkConversationSession(epoch) })
    }

    func removeMember(_ userID: Int64, channelID: Int64) async throws {
        var requested = false
        do { try await removeMember(userID, channelID: channelID, requested: &requested) }
        catch let error as ChatAPIError where !requested && !error.isDefiniteRefusal {
            throw ChatTransferError(interfaceKey: "The member list could not be checked, so nothing was changed. Try again.")
        }
    }
    private func removeMember(_ userID: Int64, channelID: Int64, requested: inout Bool) async throws {
        guard !channelManagementBusy else { throw ChatAPIError.invalidResponse }
        let epoch = connectionGeneration
        channelManagementBusy = true
        defer { if epoch == connectionGeneration { channelManagementBusy = false } }
        let (api, channel, expected) = try await channelForMembershipChange(channelID, action: "channel_kick")
        let members = Set(try await api.members(channelID: channelID))
        try checkConversationSession(expected)
        let users = try await api.users()
        try checkConversationSession(expected)
        guard userID != currentUserID, members.contains(userID),
              users.contains(where: { $0.user_id == userID && $0.type == "human" && $0.human_type == "dsm" }) else {
            throw ChatTransferError(interfaceKey: "This person cannot be removed here. Refresh the member list.")
        }
        try checkConversationSession(expected); try checkCanInteract()
        requested = true
        try await api.removeChannelMember(userID, channel: channel)
        try checkConversationSession(expected)
        // The request was accepted. A failed read from here on must not look like a refusal.
        let unconfirmed = ChatTransferError(interfaceKey: "Removal could not be confirmed. Refresh the member list before trying again.", deliveryNeedsReview: true)
        let updated: Set<Int64>
        do { updated = Set(try await api.members(channelID: channelID)) }
        catch { try checkConversationSession(expected); throw unconfirmed }
        try checkConversationSession(expected)
        guard !updated.contains(userID) else { throw unconfirmed }
    }

    /// Opening another conversation would end the editor.
    private func checkNoOpenEdit() throws {
        guard !isEditingMessage else { throw ChatTransferError(interfaceKey: "Finish editing the current message before opening a conversation.") }
    }
    func startConversation(with peers: Set<Int64>, reviewed: ChatQuickSwitchSnapshot? = nil, requiresStartPermission: Bool = false) async throws {
        try checkNoOpenEdit()
        guard !sending else { throw ChatTransferError(interfaceKey: "Another message is still being sent. Try again in a moment.") }
        guard canInteract, !channelManagementBusy, !quickSwitcherBusy,
              let me = currentUserID, !peers.isEmpty, !peers.contains(me), peers.allSatisfy({ $0 > 0 }) else { throw ChatAPIError.invalidResponse }
        try ChatConversationLimit.validate(peers: peers.count)
        let epoch = accountGeneration, origin = selection, root = threadRoot?.id
        if let reviewed { guard reviewed.accountGeneration == epoch, reviewed.ownerID == me else { throw ChatAPIError.connection } }
        channelManagementBusy = true
        defer { if epoch == accountGeneration { channelManagementBusy = false } }
        let wanted = peers.union([me])
        let fresh = try await quickSwitchSnapshot(checking: .init(people: [wanted]))
        let baseline = reviewed ?? fresh
        let original = try existingConversation(members: wanted, snapshot: baseline)
        let result = try await resolveConversationStart(members: wanted, reviewed: baseline, fresh: fresh, expectedExisting: original?.channel?.id, epoch: epoch, origin: origin, root: root)
        try checkConversationSession(epoch)
        guard origin == selection, root == threadRoot?.id, !isEditingMessage else { throw CancellationError() }
        if requiresStartPermission, !result.snapshot.canStartConversations {
            throw ChatTransferError(interfaceKey: "Your account cannot start conversations.")
        }
        applyConversationRoute(result.entry, snapshot: result.snapshot)
    }

    func canViewPostHashtags(_ post: ChatPost) -> Bool {
        currentUserID != nil && canReadMessageActionSource(post)
            && channels.first(where: { $0.id == post.channel_id })?.encrypted == false
    }
    func canChangePostHashtags(_ post: ChatPost) -> Bool {
        canViewPostHashtags(post) && canChange(post) && !postHashtagsNeedRefresh.contains(post.id)
    }
    func postHashtags(_ post: ChatPost) async throws -> ChatPostHashtagSnapshot {
        guard canViewPostHashtags(post), !pendingMessageActions.contains(post.id), let api = client else { throw ChatAPIError.unsupportedAPI }
        let epoch = connectionGeneration
        let fresh = try await readHashtagPost(post, using: api, generation: epoch) { fresh in
            guard fresh.id == post.id, fresh.channel_id == post.channel_id, (fresh.thread_id ?? 0) == (post.thread_id ?? 0),
                  canViewPostHashtags(post), canViewPostHashtags(fresh) else { throw ChatAPIError.invalidResponse }
        }
        return .init(post: fresh, accountGeneration: epoch)
    }
    /// Reads the message again when a live update, often from the change itself, replaced the first read.
    private func readHashtagPost(_ post: ChatPost, using api: ChatAPIClient, generation: Int, check: (ChatPost) throws -> Void) async throws -> ChatPost {
        var result = post
        try await withCurrentMessage(post, using: api, generation: generation) { fresh, key in
            try check(fresh)
            applyCanonical(fresh, readKey: key); postHashtagsNeedRefresh.remove(post.id)
            result = fresh
        }
        return result
    }
    func changeAdditionalHashtag(_ source: ChatPostHashtagSnapshot, hashtag: String, enabled: Bool) async throws -> ChatPostHashtagSnapshot {
        let post = source.post
        guard source.accountGeneration == connectionGeneration, canChangePostHashtags(post), ChatHashtags.valid(hashtag), let api = client else { throw ChatAPIError.unsupportedAPI }
        let epoch = connectionGeneration; var dispatched = false
        pendingMessageActions.insert(post.id)
        defer { if epoch == connectionGeneration { pendingMessageActions.remove(post.id) } }
        func check(_ value: ChatPost) throws {
            try Task.checkCancellation(); try checkConversationSession(epoch)
            guard canInteract, canViewPostHashtags(post), canViewPostHashtags(value), value.id == post.id,
                  value.channel_id == post.channel_id, (value.thread_id ?? 0) == (post.thread_id ?? 0) else { throw CancellationError() }
        }
        do {
            let fresh = try await api.post(channelID: post.channel_id, postID: post.id, threadID: post.thread_id)
            try check(fresh)
            guard fresh.message == post.message, fresh.creator_id == post.creator_id, fresh.type == post.type else { throw ChatTransferError(interfaceKey: "This message changed. Refresh its tags before continuing.") }
            let old = source.additional.filter { $0.hashtag == hashtag }
            let current = (fresh.hashtags_additional ?? []).filter { $0.hashtag == hashtag }
            if enabled && current.isEmpty && (fresh.hashtags ?? []).contains(hashtag) { throw ChatTransferError(interfaceKey: "This hashtag is already indexed for this message.") }
            let alreadyDone = enabled ? !current.isEmpty : current.isEmpty
            if !alreadyDone {
                guard enabled || !old.isEmpty && old == current else { throw ChatTransferError(interfaceKey: "Who added this tag changed. Refresh before removing it.") }
                dispatched = true
                try await api.setAdditionalHashtag(postID: post.id, hashtag: hashtag, enabled: enabled)
            }
            try check(fresh)
            let canonical = try await readHashtagPost(post, using: api, generation: epoch) { canonical in
                try check(canonical)
                let exists = (canonical.hashtags_additional ?? []).contains { $0.hashtag == hashtag }
                guard exists == enabled else { throw ChatTransferError(interfaceKey: "Could not confirm this tag change. Refresh before continuing.") }
            }
            return .init(post: canonical, accountGeneration: epoch)
        } catch {
            if dispatched { ChatLog.unconfirmed(error) }
            if dispatched, epoch == connectionGeneration { postHashtagsNeedRefresh.insert(post.id) }
            throw error
        }
    }

    func canViewReactionDetails(_ post: ChatPost) -> Bool {
        currentUserID != nil && canReadMessageActionSource(post)
    }
    func reactionDetails(_ post: ChatPost) async throws -> ChatReactionDetails {
        guard canViewReactionDetails(post), let api = client else { throw ChatAPIError.unsupportedAPI }
        let epoch = connectionGeneration
        let fresh = try await api.post(channelID: post.channel_id, postID: post.id, threadID: post.isReply ? post.thread_id : nil)
        try Task.checkCancellation(); try checkConversationSession(epoch)
        guard fresh.id == post.id, fresh.channel_id == post.channel_id, fresh.isReply == post.isReply, !post.isReply || fresh.thread_id == post.thread_id else { throw ChatAPIError.invalidResponse }
        guard canViewReactionDetails(post), canViewReactionDetails(fresh) else { throw ChatAPIError.invalidResponse }
        return ChatReactionDetails(fresh.reactions ?? [])
    }

    func canViewReadStatus(_ post:ChatPost) -> Bool {
        allowsReadStatus && currentUserID != nil && post.creator_id == currentUserID && canReadMessageActionSource(post)
    }
    func readStatus(_ post:ChatPost) async throws -> ChatPostReadStatus {
        guard canViewReadStatus(post), let api = client else { throw ChatAPIError.unsupportedAPI }
        let expected = connectionGeneration
        try checkConversationSession(expected)
        let status = try await api.readStatus(postID:post.id)
        try checkConversationSession(expected)
        guard canViewReadStatus(post) else { throw CancellationError() }
        return status
    }

    func followsThread(_ post: ChatPost) -> Bool? {
        let rootID = post.isReply ? post.thread_id ?? post.id : post.id
        return channels.first(where:{ $0.id == post.channel_id })?.subscribes.map { $0.contains(rootID) }
    }
    func collectionAllowsUnfollow(_ root: ChatPost) -> Bool {
        guard let channel = channels.first(where: { $0.id == root.channel_id }) else { return false }
        return messageChannelIsWritable(channel)
    }

    func refreshThreadCollectionChannels() async {
        refreshChannels()
        await sidebarRefreshTask?.value
    }
    func threadCollection(channelID:Int64,offset:Int) async throws -> ChatThreadCollectionPage {
        guard let api = client, channels.contains(where:{ $0.id == channelID }) else { throw ChatAPIError.unsupportedAPI }
        let expected = connectionGeneration
        try checkConversationSession(expected)
        let page = try await api.threadCollection(channelID:channelID,offset:offset)
        try checkConversationSession(expected)
        guard let channel = channels.first(where: { $0.id == channelID }) else { throw CancellationError() }
        if !page.search_results.isEmpty {
            loadThreadCollectionMembersIfNeeded(channel, using: api, generation: expected)
        }
        return page
    }

    #if DEBUG
    func readThreadMembersForTesting(_ channel: ChatChannel) {
        if let client { loadThreadCollectionMembersIfNeeded(channel, using: client, generation: connectionGeneration) }
    }
    #endif
    private func loadThreadCollectionMembersIfNeeded(_ channel: ChatChannel, using api: ChatAPIClient, generation: Int) {
        // A named direct chat can appear before the sidebar has needed to look up its members.
        guard channel.type == "anonymous", channelMemberIDs[channel.id] == nil,
              memberReadIDs[channel.id] == nil || memberReadIDs[channel.id] == parkedMemberReads[channel.id], canListMembers(channel) else { return }
        let request = UUID(), replaced = memberReadIDs[channel.id]
        memberReadIDs[channel.id] = request
        eventTasks[request] = Task { [weak self] in
            guard let self else { return }
            defer { self.eventTasks[request] = nil }
            let ids = try? await self.readMemberIDs(channel, api: api, session: generation, request: request)
            self.endMemberRead(channel, request: request, replaced: replaced, finished: ids != nil, api: api, session: generation)
        }
    }

    /// Marks conversations as read without opening them, through the newest message the server has now.
    func markRead(_ channelIDs: Set<Int64>) async {
        guard connected, let api = client, let connectionID = live?.connectionID else { return }
        let expected = connectionGeneration
        do {
            for channel in channels where channelIDs.contains(channel.id) && channel.unread > 0 {
                guard let latest = try await api.posts(channelID: channel.id).map(\.create_at).max(), latest > 0 else { continue }
                try checkConversationSession(expected)
                try await api.viewChannel(channel.id, through: Int64(max(latest, channel.last_view_at ?? 0)), connectionID: connectionID)
                try checkConversationSession(expected)
            }
            if hasUnreadThreads(in: channelIDs) { try await markThreadsRead(in: channelIDs) }
        } catch {
            guard expected == connectionGeneration, !(error is CancellationError) else { return }
            self.error = NativeLocalizedStrings.text("Could not mark everything as read. Try again.")
        }
        refreshChannels()
    }

    func hasUnreadThreads(in channelIDs: Set<Int64>) -> Bool {
        channels.contains { channelIDs.contains($0.id) && ($0.unread_thread ?? [:]).values.contains { $0 > 0 } }
    }
    /// Marks followed threads as read. Marking twice changes nothing further, so a lost
    /// reply is settled by reading the server's counts instead of being treated as unsafe.
    func markThreadsRead(in channelIDs: Set<Int64>) async throws {
        guard connected, let api = client else { throw ChatAPIError.connection }
        let expected = connectionGeneration
        // Only the conversation ID is sent, so a locked conversation can be marked too.
        let targets = channels.filter { channelIDs.contains($0.id) && $0.is_joined != false && $0.is_closed != true
            && !knownClosedChannelIDs.contains($0.id) && hasUnreadThreads(in: [$0.id]) }
        guard !targets.isEmpty else { return }
        var failure: Error?
        for channel in targets {
            do { try await api.viewAllThreads(channelID: channel.id) }
            catch {
                try checkConversationSession(expected)
                failure = error
                guard (error as? ChatAPIError)?.mayHaveAppliedMutation == true else { break }
            }
            try checkConversationSession(expected)
        }
        let canonical = try await api.channels()
        try checkConversationSession(expected)
        var unconfirmed = false
        for before in targets {
            guard let confirmed = canonical.first(where: { $0.id == before.id }), let index = channels.firstIndex(where: { $0.id == before.id }) else { continue }
            for (key, count) in before.unread_thread ?? [:] where count > 0 {
                let current = confirmed.unread_thread?[key] ?? 0
                if current >= count { unconfirmed = true }
                // A reply that arrived meanwhile has already updated this count.
                if channels[index].unread_thread?[key] == count { channels[index].unread_thread?[key] = current }
            }
        }
        if unconfirmed { throw failure ?? ChatTransferError(interfaceKey: "Some threads could not be marked as read. Refresh and try again.") }
    }

    @discardableResult func setThreadSubscription(_ root:ChatPost,enabled:Bool) async -> Bool {
        guard !root.isReply, canAct(on:root), followsThread(root) != nil, let api = client else { return false }
        let expected = connectionGeneration
        pendingMessageActions.insert(root.id); error = nil
        defer { if connectionGeneration == expected { pendingMessageActions.remove(root.id) } }
        do {
            do {
                try await api.setThreadSubscription(postID: root.id, enabled: enabled)
            } catch let failure as ChatAPIError where failure.mayHaveAppliedMutation {
                // A lost acknowledgement can follow a successful write. Confirm it with the same read.
            }
            try checkConversationSession(expected)
            guard canReadMessageActionSource(root),
                  let before = channels.first(where: { $0.id == root.channel_id }),
                  let wasFollowing = before.subscribes?.contains(root.id) else { throw ChatAPIError.invalidResponse }
            let canonical = try await api.channels()
            try checkConversationSession(expected)
            guard canReadMessageActionSource(root),
                  let confirmed = canonical.first(where: { $0.id == root.channel_id }),
                  confirmed.is_closed != true, confirmed.is_joined != false,
                  confirmed.subscribes?.contains(root.id) == enabled,
                  let index = channels.firstIndex(where: { $0.id == root.channel_id }),
                  var subscriptions = channels[index].subscribes else { throw ChatAPIError.invalidResponse }

            var channel = channels[index]
            let isFollowing = subscriptions.contains(root.id)
            if isFollowing != enabled {
                guard isFollowing == wasFollowing else { throw ChatAPIError.invalidResponse }
                if enabled { subscriptions.append(root.id) } else { subscriptions.removeAll { $0 == root.id } }
                channel.subscribes = subscriptions
            }
            let key = String(root.id)
            if channel.unread_thread?[key] == before.unread_thread?[key] {
                if let count = confirmed.unread_thread?[key] {
                    var counts = channel.unread_thread ?? [:]
                    counts[key] = count
                    channel.unread_thread = counts
                } else {
                    channel.unread_thread?.removeValue(forKey: key)
                }
            }
            channels[index] = channel
            return true
        } catch {
            guard connectionGeneration == expected else { return false }
            self.error = "Could not confirm thread following. Refresh and try again."
            return false
        }
    }

    func canBrowseHashtags(_ channelID: Int64) -> Bool { canBrowseConversationContent(channelID) }
    func canBrowseConversationContent(_ channelID: Int64) -> Bool {
        guard connected, canRead(channelID), let channel = channels.first(where: { $0.id == channelID }) else { return false }
        return !channel.encrypted && channel.is_joined != false
    }
    func channelHashtags(channelID: Int64) async throws -> [String] {
        guard canBrowseHashtags(channelID), let api = client else { throw ChatAPIError.unsupportedAPI }
        let expected = connectionGeneration
        let tags = try await api.channelHashtags(channelID:channelID)
        try checkConversationSession(expected)
        guard canBrowseHashtags(channelID) else { throw CancellationError() }
        return tags
    }

    func searchMessages(query: String, channelID: Int64?, offset: Int, hashtag: String? = nil, filters: ChatSearchFilters = .init()) async throws -> ChatSearchPage {
        guard let api = client else { throw ChatAPIError.connection }
        let expected = connectionGeneration
        try checkConversationSession(expected)
        if hashtag != nil { guard let channelID, canBrowseHashtags(channelID) else { throw ChatAPIError.unsupportedAPI } }
        let result = try await api.searchMessages(query: query, channelID: channelID, offset: offset, hashtag: hashtag, filters: filters)
        try checkConversationSession(expected)
        return result
    }

    func canReceiveConversationFileDrop(inThread:Bool = false) -> Bool {
        canInteract && selectedConversationIsWritable && !sending && !isEditingMessage && !preparingComposerAttachment && attachmentBatch == nil
            && selection.map(canRead) == true && (!inThread || canComposeInThread)
    }
    @discardableResult func receiveConversationFileDrop(_ providers:[NSItemProvider],inThread:Bool = false) -> Bool {
        guard !providers.isEmpty else { return false }
        return receiveDrop(inThread:inThread) { try await NativeConversationFileDropReader.readAttachments(providers) }
    }
    /// Mail, Photos and some browsers write a dropped file only after the drop.
    @discardableResult func receivePromisedFiles(from pasteboard:NSPasteboard,inThread:Bool = false) -> Bool {
        guard canReceiveConversationFileDrop(inThread:inThread),let promised = NativePromisedFiles(pasteboard) else { return false }
        return receiveDrop(inThread:inThread) { try await promised.attachments() }
    }

    private func receiveDrop(inThread:Bool,read:@escaping @MainActor () async throws -> NativeConversationDropAttachments) -> Bool {
        guard canReceiveConversationFileDrop(inThread:inThread),let channel = selectedChannel else { return false }
        let context = ComposerAttachmentContext(channelID:channel.id,rootID:inThread ? threadRoot?.id : nil,encrypted:channel.encrypted,keyEnvelope:channel.channel_key_enc)
        let expected = connectionGeneration,expectedEncryption = encryptionGeneration,key = UUID()
        error = nil;composerAttachmentRequestID = key;composerAttachmentContext = context;preparingComposerAttachment = true
        updateReadingVisibility(active:false,atBottom:false);updateThreadReadingVisibility(active:false,atBottom:false)
        composerAttachmentTask = Task { [weak self] in
            defer {
                if let self,self.composerAttachmentRequestID == key {
                    self.preparingComposerAttachment = false;self.composerAttachmentTask = nil;self.composerAttachmentContext = nil;self.composerAttachmentRequestID = nil
                }
            }
            do {
                let attachments = try await read()
                // Generated raster files belong to this read until an active
                // review takes ownership. Retired destinations leave no cache.
                var unclaimedFiles = attachments.generatedFiles
                defer { for file in unclaimedFiles { NativeComposerAttachmentReader.removeGeneratedFile(file) } }
                guard let self,!Task.isCancelled,self.composerAttachmentRequestID == key,self.connectionGeneration == expected,
                      self.selection == context.channelID,self.connected,self.canRead(context.channelID),!self.sending,!self.isEditingMessage,
                      context.rootID == nil || self.threadRoot?.id == context.rootID,
                      !context.encrypted || self.encryptionGeneration == expectedEncryption,
                      self.selectedChannel?.encrypted == context.encrypted,self.selectedChannel?.channel_key_enc == context.keyEnvelope else { return }
                self.generatedComposerFiles.formUnion(attachments.generatedFiles)
                self.preparingComposerAttachment = false;self.stageAttachments(attachments.files,inThread:inThread,skippedFolders:attachments.skippedFolders)
                let staged = Set(self.attachmentBatch?.items.compactMap(\.localFile) ?? [])
                for file in attachments.generatedFiles {
                    if staged.contains(file) { unclaimedFiles.remove(file) }
                    else { self.generatedComposerFiles.remove(file) }
                }
            } catch {
                guard let self,!Task.isCancelled,self.composerAttachmentRequestID == key,self.connectionGeneration == expected else { return }
                self.error = (error as? ChatTransferError)?.message ?? "Could not read the dropped files. Save them locally and try again."
            }
        }
        return true
    }

    func receiveComposerAttachment(_ input:NativeComposerAttachmentInput,inThread:Bool = false) {
        guard !sending else { error = Self.filesWaitForMessage;return }
        guard canInteract,selectedConversationIsWritable,!isEditingMessage,let channel = selectedChannel,canRead(channel.id),
              !inThread || canComposeInThread else { error = "Connect to a readable conversation before attaching files.";return }
        guard !preparingComposerAttachment else { error = "Wait for the attachment to finish preparing.";return }
        switch input {
        case .none:return
        case .invalid(let message):error = message
        case .promised(let files):_ = receiveDrop(inThread:inThread) { try await files.attachments() }
        case .files(let files):
            stageSelectedFiles(files,inThread:inThread)
        case .image(let data,let format):
            prepareComposerAttachments([.image(data,format)], channel:channel, inThread:inThread)
        case .items(let items):
            prepareComposerAttachments(items, channel:channel, inThread:inThread)
        }
    }
    private func prepareComposerAttachments(_ items:[NativeComposerAttachmentItem],channel:ChatChannel,inThread:Bool) {
        let context = ComposerAttachmentContext(channelID:channel.id,rootID:inThread ? threadRoot?.id : nil,encrypted:channel.encrypted,keyEnvelope:channel.channel_key_enc)
        let expected = connectionGeneration,expectedEncryption = encryptionGeneration,key = UUID()
        composerAttachmentRequestID = key;composerAttachmentContext = context;preparingComposerAttachment = true
        updateReadingVisibility(active:false,atBottom:false);updateThreadReadingVisibility(active:false,atBottom:false)
        composerAttachmentTask = Task { [weak self] in
            defer {
                if let self,self.composerAttachmentRequestID == key { self.preparingComposerAttachment = false;self.composerAttachmentTask = nil;self.composerAttachmentContext = nil;self.composerAttachmentRequestID = nil }
            }
            do {
                let work = Task.detached(priority:.userInitiated) { try NativeComposerAttachmentReader.prepare(items) }
                let attachments = try await withTaskCancellationHandler(operation:{ try await work.value },onCancel:{ work.cancel() })
                var unclaimedFiles = attachments.generatedFiles
                defer { for file in unclaimedFiles { NativeComposerAttachmentReader.removeGeneratedFile(file) } }
                guard let self,!Task.isCancelled,self.composerAttachmentRequestID == key,self.connectionGeneration == expected,
                      self.selection == context.channelID,self.connected,self.canRead(context.channelID),!self.sending,!self.isEditingMessage,
                      context.rootID == nil || self.threadRoot?.id == context.rootID,
                      !context.encrypted || self.encryptionGeneration == expectedEncryption,
                      self.selectedChannel?.encrypted == context.encrypted,self.selectedChannel?.channel_key_enc == context.keyEnvelope else { return }
                self.generatedComposerFiles.formUnion(attachments.generatedFiles)
                self.preparingComposerAttachment = false
                self.stageAttachments(attachments.files,inThread:inThread,skippedFolders:attachments.skippedFolders)
                let staged = Set(self.attachmentBatch?.items.compactMap(\.localFile) ?? [])
                for file in attachments.generatedFiles {
                    if staged.contains(file) { unclaimedFiles.remove(file) }
                    else { self.generatedComposerFiles.remove(file) }
                }
            } catch {
                guard let self,self.composerAttachmentRequestID == key,!Task.isCancelled else { return }
                self.error = (error as? LocalizedError)?.errorDescription ?? NativeLocalizedStrings.text("Could not prepare these clipboard attachments.")
            }
        }
    }
    func ownsScreenshot(_ file: URL) -> Bool {
        generatedComposerFiles.contains(file) && NativeGeneratedFiles.shared.kind(of: file) == .screenshot
    }

    func captureScreenshot(inThread: Bool = false, replacing itemID: UUID? = nil,
                           capture: @escaping @Sendable () async throws -> Data? = NativeScreenshotCapture.capture) {
        prepareScreenshot(inThread: inThread, replacing: itemID, usingPicker: true, image: capture)
    }

    func cropScreenshot(_ target: NativeScreenshotCrop.Target, to rect: CGRect) {
        guard let batch = attachmentBatch, batch.items.first(where: { $0.id == target.id })?.localFile == target.file else { return }
        prepareScreenshot(inThread: batch.rootID != nil, replacing: target.id, usingPicker: false) {
            try await NativeScreenshotCrop.render(target.file, rect: rect)
        }
    }

    private func prepareScreenshot(inThread: Bool, replacing itemID: UUID?, usingPicker: Bool,
                                   image: @escaping @Sendable () async throws -> Data?) {
        guard (usingPicker ? canInteract : connected), selectedConversationIsWritable, !sending, !isEditingMessage, !preparingComposerAttachment, let channel = selectedChannel,
              canRead(channel.id), !inThread || (usingPicker ? canComposeInThread : threadRoot != nil) else { return }
        let batch = attachmentBatch
        let original: URL?
        if let itemID {
            guard let batch, !batch.sending, attachmentBatchSession == connectionGeneration,
                  batch.channelID == channel.id, batch.rootID == (inThread ? threadRoot?.id : nil),
                  let item = batch.items.first(where: { $0.id == itemID && $0.state == .queued }),
                  let file = item.localFile, ownsScreenshot(file) else { return }
            original = file
            batch.validationError = nil
        } else {
            guard batch == nil, ChatMessageText.isAllowed(inThread ? replyDraft : draft) else { return }
            original = nil
        }
        let context = ComposerAttachmentContext(channelID:channel.id,rootID:inThread ? threadRoot?.id : nil,encrypted:channel.encrypted,keyEnvelope:channel.channel_key_enc)
        let expected = connectionGeneration,expectedEncryption = encryptionGeneration,key = UUID()
        composerAttachmentRequestID = key;composerAttachmentContext = context;preparingComposerAttachment = true;capturingScreenshot = usingPicker
        updateReadingVisibility(active:false,atBottom:false);updateThreadReadingVisibility(active:false,atBottom:false)
        composerAttachmentTask = Task { [weak self] in
            defer {if let self,self.composerAttachmentRequestID == key {self.preparingComposerAttachment = false;self.capturingScreenshot = false;self.composerAttachmentTask = nil;self.composerAttachmentContext = nil;self.composerAttachmentRequestID = nil}}
            do {
                guard let data = try await image() else {return}
                try Task.checkCancellation()
                let work = Task.detached(priority:.userInitiated) {try NativeComposerAttachmentReader.writeImage(data,format:"png",kind:.screenshot)}
                let file = try await withTaskCancellationHandler(operation:{try await work.value},onCancel:{work.cancel()})
                guard let self,!Task.isCancelled,self.composerAttachmentRequestID == key,self.connectionGeneration == expected,self.selection == context.channelID,self.connected,self.canRead(context.channelID),!self.isEditingMessage,!self.sending,context.rootID == nil || self.threadRoot?.id == context.rootID,!context.encrypted || self.encryptionGeneration == expectedEncryption,self.selectedChannel?.encrypted == context.encrypted,self.selectedChannel?.channel_key_enc == context.keyEnvelope else {NativeComposerAttachmentReader.removeGeneratedFile(file);return}
                if let itemID, let batch, let original {
                    guard self.attachmentBatch === batch, batch.replaceQueuedFile(itemID, original: original, with: file) else {
                        NativeComposerAttachmentReader.removeGeneratedFile(file)
                        return
                    }
                    self.generatedComposerFiles.insert(file)
                    self.generatedComposerFiles.remove(original)
                    NativeComposerAttachmentReader.removeGeneratedFile(original)
                } else {
                    self.generatedComposerFiles.insert(file)
                    self.preparingComposerAttachment = false
                    self.stageAttachments([file], inThread: inThread)
                    if self.attachmentBatch?.items.contains(where: { $0.localFile == file }) != true {
                        self.generatedComposerFiles.remove(file)
                        NativeComposerAttachmentReader.removeGeneratedFile(file)
                    }
                }
            } catch is CancellationError {} catch {
                guard let self,self.composerAttachmentRequestID == key,!Task.isCancelled else {return}
                let message = (error as? LocalizedError)?.errorDescription ?? NativeLocalizedStrings.text("Could not prepare the screenshot. Try capturing a smaller area.")
                if let batch { batch.validationError = message } else { self.error = message }
            }
        }
    }
    func saveScreenshotCopy(itemID:UUID,chooseDestination:((String) async -> URL?)? = nil) async throws -> Bool {
        guard let batch = attachmentBatch,!batch.sending,let file = batch.items.first(where:{$0.id == itemID})?.localFile,ownsScreenshot(file),canRead(batch.channelID) else {throw CancellationError()}
        let epoch = connectionGeneration,encryptionEpoch = encryptionGeneration,batchID = batch.id
        let destination:URL?
        if let chooseDestination {destination = await chooseDestination(file.lastPathComponent)}
        else {
            let panel = NSSavePanel();panel.title = "Save screenshot copy";panel.nameFieldStringValue = file.lastPathComponent
            panel.allowedContentTypes = [.png]
            let accepted = await withCheckedContinuation {continuation in panel.begin {continuation.resume(returning:$0 == .OK)}}
            destination = accepted ? panel.url : nil
        }
        guard let destination else {return false}
        func stillOwnsCapture()->Bool {connectionGeneration == epoch && (!batch.encrypted || encryptionGeneration == encryptionEpoch) && attachmentBatch?.id == batchID && attachmentBatch?.sending == false && attachmentBatch?.items.contains(where:{$0.id == itemID && $0.localFile == file}) == true && generatedComposerFiles.contains(file) && canRead(batch.channelID)}
        guard !Task.isCancelled,stillOwnsCapture() else {throw CancellationError()}
        let work = Task.detached(priority:.userInitiated) {try NativeScreenshotCopy.stage(file,to:destination)}
        let staged = try await withTaskCancellationHandler(operation:{try await work.value},onCancel:{work.cancel()})
        defer {try? FileManager.default.removeItem(at:staged)}
        guard !Task.isCancelled,stillOwnsCapture() else {throw CancellationError()}
        try NativeScreenshotCopy.commit(staged,to:destination);return true
    }
    func isPreparingAttachment(channelID: Int64?, rootID: Int64?) -> Bool {
        guard preparingComposerAttachment, !capturingScreenshot, let context = composerAttachmentContext else { return false }
        return context.channelID == channelID && context.rootID == rootID
    }
    func cancelAttachmentPreparation() { if preparingComposerAttachment { cancelComposerAttachmentPreparation() } }
    func cancelScreenshotCapture() {if capturingScreenshot {cancelComposerAttachmentPreparation()}}
    private func cancelComposerAttachmentPreparation() {
        composerAttachmentTask?.cancel();composerAttachmentTask = nil;composerAttachmentRequestID = nil
        composerAttachmentContext = nil;preparingComposerAttachment = false;capturingScreenshot = false
    }
    private func clearGeneratedFiles(of batch:NativeAttachmentBatch) {
        for file in batch.items.compactMap(\.localFile) where generatedComposerFiles.remove(file) != nil {
            NativeComposerAttachmentReader.removeGeneratedFile(file)
        }
    }

    private func cancelAttachmentPicker() {
        let panel = attachmentPicker?.panel
        attachmentPicker = nil
        panel?.cancel(nil)
    }

    func chooseAttachment(inThread: Bool = false, selectFiles: @MainActor (NSOpenPanel) async -> [URL] = { panel in
        await withCheckedContinuation { continuation in
            panel.begin { result in continuation.resume(returning: result == .OK ? panel.urls : []) }
        }
    }) async {
        guard canInteract, selectedConversationIsWritable, !preparingComposerAttachment, !isEditingMessage, !sending,
              let channel = selectedChannel, channel.is_joined != false, canRead(channel.id) else { return }
        if let warning = ChatMessageText.warning(for: inThread ? replyDraft : draft) { error = warning; return }
        let rootID = inThread ? threadRoot?.id : nil
        guard !inThread || (rootID != nil && canComposeInThread) else { return }

        let accountGeneration = connectionGeneration, keyGeneration = encryptionGeneration
        cancelAttachmentPicker()
        let picker = NSOpenPanel()
        picker.title = "Attach files to " + title(channel)
        picker.canChooseDirectories = false
        picker.canChooseFiles = true
        picker.allowsMultipleSelection = true
        attachmentPicker = (picker, ComposerAttachmentContext(channelID: channel.id, rootID: rootID, encrypted: channel.encrypted, keyEnvelope: channel.channel_key_enc))
        let files = await selectFiles(picker)
        // A cancelled panel can still deliver its completion after another review opens.
        guard attachmentPicker?.panel === picker else { return }
        attachmentPicker = nil
        guard !Task.isCancelled, !files.isEmpty, selection == channel.id, connected, !isEditingMessage, !sending,
              connectionGeneration == accountGeneration, !inThread || threadRoot?.id == rootID,
              !channel.encrypted || encryptionGeneration == keyGeneration,
              selectedChannel?.encrypted == channel.encrypted, selectedChannel?.channel_key_enc == channel.channel_key_enc,
              selectedChannel?.is_joined != false, canRead(channel.id) else { return }
        stageSelectedFiles(files, inThread: inThread)
    }

    /// Some documents are folders that look like a file, so the file picker offers them too.
    private func stageSelectedFiles(_ files:[URL],inThread:Bool) {
        let selection = ChatAttachmentSelection.withoutFolders(files)
        guard !selection.files.contains(where:ChatAttachmentSelection.isFolder) else {
            let message = NativeLocalizedStrings.text("A selected file is unavailable or unreadable. Choose saved files rather than folders or shortcuts.")
            // The review covers the conversation, so it has to say this itself.
            if let batch = attachmentBatch { batch.validationError = message } else { error = message }
            return
        }
        stageAttachments(selection.files,inThread:inThread,skippedFolders:selection.folders)
    }
    /// Files chosen while live updates reconnect are kept. Only Send needs the live connection.
    private var canStageFiles:Bool {
        connected && !selectedBotInteractionBlocked && selection.map { pendingChannelClosures[$0] == nil && !knownClosedChannelIDs.contains($0) } == true
    }
    func stageAttachments(_ files:[URL],inThread:Bool = false,skippedFolders:[URL] = []) {
        guard canStageFiles,selectedConversationIsWritable,!preparingComposerAttachment,!sending,!isEditingMessage,let channel = selectedChannel,canRead(channel.id),
              !inThread || threadRoot.map({ $0.channel_id == channel.id && ($0.delete_at ?? 0) == 0 && !deletedPostIDs.contains($0.id) }) == true else { return }
        let local:[URL]
        do {local = try ChatAttachmentSelection.localFiles(files)}
        catch {self.error = (error as? LocalizedError)?.errorDescription ?? NativeLocalizedStrings.text("Choose local files to attach. No files were added.");return}
        guard !local.isEmpty else { error = "Choose local files to attach.";return }
        let rootID = inThread ? threadRoot?.id : nil
        guard !inThread || rootID != nil else { return }
        // Files of another place are never replaced. They go back to the upload list, and their text to its composer.
        if let batch = attachmentBatch,batch.channelID != channel.id || batch.rootID != rootID || attachmentBatchSession != connectionGeneration { dismissAttachmentBatch() }
        let caption = inThread ? replyDraft : draft
        if let warning = ChatMessageText.warning(for:caption) { error = warning;return }
        if let batch = attachmentBatch,batch.channelID == channel.id,batch.rootID == rootID,attachmentBatchSession == connectionGeneration {
            guard batch.append(local) else {error = batch.validationError ?? "Could not add these files. No files were added.";return}
            batch.skippedFolders += skippedFolders.filter { !batch.skippedFolders.contains($0) }
        } else {
            attachmentBatch = NativeAttachmentBatch(files:local,caption:caption,channelID:channel.id,channelTitle:title(channel),rootID:rootID,encrypted:channel.encrypted,keyEnvelope:channel.channel_key_enc)
            attachmentBatchSession = connectionGeneration
            attachmentBatch?.skippedFolders = skippedFolders
        }
        updateReadingVisibility(active:false,atBottom:false)
        updateThreadReadingVisibility(active:false,atBottom:false)
        error = nil
    }

    /// Hands the reviewed files to the upload queue. The review closes and the conversation stays free.
    func sendAttachmentBatch() {
        guard !preparingComposerAttachment,let batch = attachmentBatch,batch.canSend,attachmentBatchSession == connectionGeneration,
              canInteract,selectedConversationIsWritable,!isEditingMessage,selection == batch.channelID,
              let channel = selectedChannel,let api = client else { return }
        let key:Data?
        do { key = channel.encrypted ? try encryption.key(for:channel) : nil }
        catch { self.error = "Unlock this conversation before attaching files.";return }
        let epoch = connectionGeneration,encryptionEpoch = encryptionGeneration
        guard uploadReadiness(batch,epoch:epoch,encryptionEpoch:encryptionEpoch) == .ready else {
            batch.validationError = NativeLocalizedStrings.text("Files can’t be sent to this conversation now. Nothing was sent.");return
        }
        let delivery = NativeUploadQueue.Delivery(readiness:{ [weak self] in
            self?.uploadReadiness(batch,epoch:epoch,encryptionEpoch:encryptionEpoch) ?? .refused
        },send:{ [weak self] item,progress in
            guard let self,self.connectionGeneration == epoch,let connectionID = self.live?.connectionID else { throw ChatAttachmentPreflightFailure(CancellationError()) }
            if let nasFile = item.nasFile {return try await self.sendReviewedNASFile(nasFile,batch:batch,caption:ChatMessageText.outgoing(item.caption),connectionID:connectionID,epoch:epoch)}
            guard let localFile = item.localFile else {throw ChatAPIError.invalidResponse}
            let pastedText = self.generatedComposerFiles.contains(localFile) && NativeGeneratedFiles.shared.kind(of:localFile) == .text
            return try await api.uploadAttachment(channelID:batch.channelID,file:localFile,caption:ChatMessageText.outgoing(item.caption),connectionID:connectionID,threadID:batch.rootID ?? 0,encryptionKey:key,fileType:pastedText ? .plainText : .binary,onProgress:progress)
        },received:{ [weak self] post,item in
            guard let self,self.connectionGeneration == epoch else { return }
            self.applyCanonical(post)
            if batch.takenDraft != nil,batch.carriesOriginalCaption(item) { batch.takenDraft = nil;batch.takenAttempt = nil }
            if !item.caption.isEmpty { self.flushRecoverableDrafts() }
            if let rootID = batch.rootID { self.refreshThreadHeader(channelID:batch.channelID,rootID:rootID) }
        })
        // The text leaves the composer with its file, so that it cannot go out twice.
        if batch.nextSendCarriesOriginalCaption { takeDraft(of:batch) }
        // Text that left with an earlier Send, but was removed from every file since, was not sent.
        if let text = batch.takenDraft,!batch.draftHasCarrier { batch.takenDraft = nil;returnToComposer(text,of:batch) }
        error = nil;uploadStopApproved = false
        let reader = historyViewportToken
        attachmentBatch = nil;attachmentBatchSession = nil
        uploads.add(batch,delivery:delivery)
        persistRecoverableDrafts()
        // Move to the newest messages now, on the person's own action. A finished upload must not move a reader later.
        if let rootID = batch.rootID { returnToLatestAfterReply(in:rootID) } else { returnToLatestAfterSend(from:reader) }
    }
    private func uploadReadiness(_ batch:NativeAttachmentBatch,epoch:Int,encryptionEpoch:Int) -> NativeUploadQueue.Readiness {
        guard connectionGeneration == epoch,connected,let channel = channels.first(where:{ $0.id == batch.channelID }),
              channel.is_joined != false,channel.is_closed != true,channel.encrypted == batch.encrypted,channel.channel_key_enc == batch.keyEnvelope,
              canRead(channel),!batch.encrypted || encryptionGeneration == encryptionEpoch,readOnlyConversation(channel) == nil,
              pendingChannelClosures[channel.id] == nil,!knownClosedChannelIDs.contains(channel.id),
              batch.rootID.map(deletedPostIDs.contains) != true else { return .refused }
        return liveStatus == .live && live?.connectionID != nil ? .ready : .offline
    }
    func reviewUploads(_ id:UUID) {
        guard attachmentBatch == nil,!preparingComposerAttachment,!isEditingMessage,
              let batch = uploads.jobs.first(where:{ $0.id == id && $0.state == .stopped && $0.batch.channelID == selection })?.batch else { return }
        // Open the review first. Its files must count as unsent while they leave the queue.
        attachmentBatch = batch;attachmentBatchSession = connectionGeneration
        _ = uploads.takeStopped(id)
        batch.readyBlockedFiles()
        updateReadingVisibility(active:false,atBottom:false);updateThreadReadingVisibility(active:false,atBottom:false)
    }
    func discardUploads(_ id:UUID) {
        guard let batch = uploads.takeStopped(id) else { return }
        release(batch);dismissSettledUploadNotices()
    }
    /// The size limit of the server, read as soon as there are local files to check.
    func readAttachmentLimit(for batch:NativeAttachmentBatch) async {
        guard batch.sizeLimit == nil,batch.items.contains(where:{ $0.localFile != nil }),let api = client else { return }
        let epoch = connectionGeneration
        // The size is checked again when the file is sent, so a failed read only means a later answer.
        guard let limit = try? await api.attachmentSizeLimit(),connectionGeneration == epoch else { return }
        batch.sizeLimit = limit
    }
    func nasPicture(_ file:ChatNASFile,for batch:NativeAttachmentBatch) async -> CGImage? {
        guard attachmentBatch === batch,attachmentBatchSession == connectionGeneration,let api = client else { return nil }
        let epoch = connectionGeneration
        guard let data = try? await api.nasThumbnail(path:file.path) else { return nil }
        let image = await Task.detached(priority:.utility) { NativeNASPictures.decode(data) }.value
        return connectionGeneration == epoch && attachmentBatch === batch ? image : nil
    }
    func removeUnsendableAttachments(from batch:NativeAttachmentBatch) {
        for item in batch.items where item.issue != nil && item.state == .queued { removeAttachment(item.id,from:batch) }
    }
    func removeAttachment(_ id: UUID, from batch: NativeAttachmentBatch) {
        let held = batch.heldTexts
        guard attachmentBatch === batch, let item = batch.remove(id) else { return }
        if !batch.draftHasCarrier { batch.takenDraft = nil }
        let returned = held.filter { !batch.heldTexts.contains($0) }
        if !returned.isEmpty {
            // The composer's own text goes to the file that still has it, or is replaced by its changed copy.
            if batch.draftHasCarrier { takeDraft(of: batch) }
            else if batch.replacesOriginalCaption(item) { takeDraft(of: batch); batch.takenDraft = nil }
            returnToComposer(returned.joined(separator: "\n"), of: batch)
        }
        guard let file = item.localFile, generatedComposerFiles.remove(file) != nil else { return }
        NativeComposerAttachmentReader.removeGeneratedFile(file)
    }

    /// Files that were already handed over for sending go back to their conversation. New ones leave the review for good.
    func dismissAttachmentBatch() { closeAttachmentReview(keepingFiles:true) }
    func discardAttachmentBatch() { closeAttachmentReview(keepingFiles:false) }
    private func closeAttachmentReview(keepingFiles:Bool) {
        guard let batch = attachmentBatch else { return }
        if preparingComposerAttachment { cancelAttachmentPreparation() }
        attachmentBatch = nil;attachmentBatchSession = nil
        if keepingFiles,batch.hasLeftReview,!batch.items.isEmpty,!batch.finished { uploads.keep(batch);return }
        release(batch);dismissSettledUploadNotices()
    }
    /// The only end of a review or an upload. Captions are messages too, so text that was not sent returns to the composer.
    private func release(_ batch:NativeAttachmentBatch) {
        clearGeneratedFiles(of:batch)
        guard batch.writtenText != nil else { return }
        // The composer's text comes along if a file still has it, and returns as it was last written here.
        if batch.draftHasCarrier { takeDraft(of:batch) }
        if let text = batch.writtenText { batch.takenDraft = nil;returnToComposer(text,of:batch) }
    }
    /// The composer's text now belongs to the files. Text that was changed since the review opened stays.
    private func takeDraft(of batch:NativeAttachmentBatch) {
        let composerText = (batch.rootID.map { threadDrafts[$0] } ?? drafts[batch.channelID]) ?? ""
        guard batch.draftIsInComposer,!batch.originalCaption.isEmpty,composerText.utf8.elementsEqual(batch.originalCaption.utf8) else { return }
        batch.takeDraft()
        batch.takenAttempt = deliveryChecks.attempts[.init(channelID:batch.channelID,rootID:batch.rootID)]
        clearComposerDraft(ifUnchanged:batch.originalCaption,channelID:batch.channelID,rootID:batch.rootID)
    }
    /// Pictures and files that exist only here cannot be attached again.
    private func removedFilesNote(_ batches:[NativeAttachmentBatch]) -> String {
        let removed = batches.contains { batch in batch.items.contains { item in
            switch item.state { case .sent: return false;default: return item.localFile.map(generatedComposerFiles.contains) == true }
        } }
        return removed ? " " + NativeLocalizedStrings.text("Screenshots and pasted files that were not sent are no longer available.") : ""
    }
    private func dropUploads(where matches:(NativeAttachmentBatch) -> Bool) -> (batches:[NativeAttachmentBatch],removedFilesNote:String) {
        let batches = uploads.drop(where:matches),note = removedFilesNote(batches)
        batches.forEach(release)
        return (batches,note)
    }
    private func dropUploadsOfChangedConversations() {
        let lost = dropUploads { batch in
            let current = channels.first { $0.id == batch.channelID }
            return current == nil || current?.is_joined == false || current?.encrypted != batch.encrypted || current?.channel_key_enc != batch.keyEnvelope
        }
        guard let first = lost.batches.first else { return }
        showNotice(.init(kind:.upload,text:NativeLocalizedStrings.object("Uploads to %@ stopped because the conversation changed or is no longer available. Check it before attaching the files again.",first.channelTitle) + lost.removedFilesNote))
    }
    private func returnToComposer(_ text:String,of batch:NativeAttachmentBatch) {
        // Text for a deleted thread stays a reply. It is offered for copying, and never goes out to the conversation.
        let rootID = batch.rootID
        let newer = (rootID.map { threadDrafts[$0] } ?? drafts[batch.channelID]) ?? "",restored = NativeUploadQueue.text(text,before:newer)
        if let rootID {
            threadDraftChannelIDs[rootID] = batch.channelID
            threadDrafts[rootID] = restored
            if batch.encrypted { encryptedDraftThreads.insert(rootID) }
        } else {
            drafts[batch.channelID] = restored
            if batch.encrypted { encryptedDraftChannels.insert(batch.channelID) }
        }
        returnedComposerText.send(.init(channelID:batch.channelID,rootID:rootID,length:restored.utf16.count-newer.utf16.count,before:newer))
        if let attempt = deliveryDoubt(of:batch,in:restored) { noteUnconfirmedDelivery(attempt,channelID:batch.channelID,rootID:rootID) }
        if batch.takenDraft == nil { batch.takenAttempt = nil }
    }
    private func uploadsChanged() {
        // Buttons elsewhere depend on whether a conversation has files on their way.
        objectWillChange.send()
        dismissSettledUploadNotices()
    }
    private func uploadEnded(_ batch:NativeAttachmentBatch,_ state:NativeUploadQueue.Job.State?) {
        guard state == .stopped else { release(batch);return }
        // Its own conversation shows the files. Elsewhere this is the way back to them.
        guard selection != batch.channelID else { return }
        showNotice(.init(kind:.upload,text:NativeLocalizedStrings.object("Some files may not have been sent to %@.",batch.channelTitle),opensChannelID:batch.channelID))
    }

    struct AttachmentIdentity: Hashable {
        let account: Int
        let encryptionGeneration: Int?
        let channelID: Int64
        let channelKey: String?
        let postID: Int64
        let creatorID: Int64
        let threadID: Int64
        let createdAt: Double
        let postType: String
        let fileID: String?
        let filename: String?
        let byteCount: Int64?
        let mediaType: String?
        let width: Int?
        let height: Int?

        var cacheKey: NSObject { AnyHashable(self) as NSObject }
    }

    func thumbnailIdentity(for displayed: ChatPost) -> AttachmentIdentity? {
        guard client != nil, canReadImageSource(displayed), let post = attachmentInReader(displayed),
              post.file_props?.is_image == true else { return nil }
        return attachmentIdentity(for: post)
    }

    private func attachmentIdentity(for post: ChatPost) -> AttachmentIdentity? {
        guard let file = post.file_props, let channel = channels.first(where: { $0.id == post.channel_id }) else { return nil }
        return AttachmentIdentity(account: connectionGeneration, encryptionGeneration: channel.encrypted ? encryptionGeneration : nil,
                                 channelID: channel.id, channelKey: channel.channel_key_enc, postID: post.id,
                                 creatorID: post.creator_id, threadID: post.isReply ? post.thread_id ?? 0 : 0,
                                 createdAt: post.create_at, postType: post.type, fileID: file.id, filename: file.name,
                                 byteCount: file.size, mediaType: file.mediaType, width: file.image?.width, height: file.image?.height)
    }

    // A reconnect or key change retries missing photos. Completed thumbnails
    // keep their source identity while the reader still has access.
    struct ThumbnailRequest: Hashable {
        let source: AttachmentIdentity
        let readGeneration: Int
    }

    func thumbnailRequest(for post: ChatPost) -> ThumbnailRequest? {
        thumbnailIdentity(for: post).map { ThumbnailRequest(source: $0, readGeneration: thumbnailReadGeneration) }
    }

    func cachedThumbnail(for post: ChatPost) -> NSImage? {
        guard let key = thumbnailIdentity(for: post) else { return nil }
        return thumbnailCache.object(forKey: key.cacheKey)
    }

    func thumbnail(for post: ChatPost) async -> NSImage? {
        guard !Task.isCancelled, let api = client, let request = thumbnailRequest(for: post),
              let channel = channels.first(where: { $0.id == post.channel_id }) else { return nil }
        if let image = thumbnailCache.object(forKey: request.source.cacheKey) { return image }
        let load: Task<NSImage?, Never>
        if let existing = thumbnailLoads[request] {
            load = existing
        } else if !channel.encrypted && thumbnailLoads.count < 8 {
            // A recycled row may disappear while a small server thumbnail is in transit.
            // Bound the reads that can outlive their row and share them with subsequent mounts.
            load = Task { await fetchThumbnail(post, channel: channel, request: request, api: api) }
            thumbnailLoads[request] = load
        } else {
            return await fetchThumbnail(post, channel: channel, request: request, api: api)
        }
        let image = await load.value
        if thumbnailLoads[request] == load { thumbnailLoads.removeValue(forKey: request) }
        guard !Task.isCancelled, thumbnailRequest(for: post) == request else { return nil }
        return image
    }

    private func fetchThumbnail(_ post: ChatPost, channel: ChatChannel, request: ThumbnailRequest, api: ChatAPIClient) async -> NSImage? {
        guard !Task.isCancelled, thumbnailRequest(for: post) == request else { return nil }
        do {
            let bytes: Data
            if channel.encrypted {
                let secret = try encryption.key(for: channel)
                let id = UUID()
                let transfer = Task { try await api.encryptedImageData(postID: post.id, key: secret) }
                encryptedPreviewTasks[id] = transfer
                defer { encryptedPreviewTasks[id] = nil }
                bytes = try await withTaskCancellationHandler(operation: { try await transfer.value },
                                                               onCancel: { transfer.cancel() })
            } else { bytes = try await api.thumbnail(postID: post.id) }
            guard let thumbnail = await NativeInlineImagePreview.load(bytes),
                  !Task.isCancelled, thumbnailRequest(for: post) == request else { return nil }
            thumbnailCache.setObject(thumbnail.image,forKey:request.source.cacheKey,cost:thumbnail.cost)
            return thumbnail.image
        } catch { return nil }
    }

    private func cancelInlineLinkPreviews() {
        linkPreviewGeneration = UUID()
        #if DEBUG
        debugLinkPreviewEvents = [:];debugLinkPreviewEventOrder = []
        #endif
        for task in linkPreviewTasks.values { task.cancel() }
        linkPreviewTasks.removeAll()
        for key in inlinePreviewCacheKeys.allObjects { thumbnailCache.removeObject(forKey: key) }
        inlinePreviewCacheKeys.removeAllObjects()
    }

    private func refreshDisplaySettings() {
        guard let api = client else { return }
        let revision = UUID(); displaySettingsRevision = revision
        // Link cards keep the last known setting. Hiding them for a moment would close a video that is playing.
        messageEditPolicy = nil; allowsReadStatus = false
        let expected = connectionGeneration
        eventTasks[revision] = Task { [weak self] in
            defer { self?.eventTasks[revision] = nil }
            var settings: ChatDisplaySettings?
            // Without an answer, link previews and read marks would stay hidden until the next connection.
            for delay: UInt64 in [0, 5, 20, 60] {
                do {
                    try await Task.sleep(nanoseconds: delay * 1_000_000_000)
                    settings = try await api.displaySettings(); break
                } catch {
                    if error is CancellationError || Task.isCancelled { return }
                    // Asking again only helps when the answer was lost.
                    guard (error as? ChatAPIError)?.mayHaveAppliedMutation == true || ChatReadReceiptRetry.isTransient(error) else { break }
                }
            }
            guard let self, !Task.isCancelled, self.connectionGeneration == expected,
                  self.displaySettingsRevision == revision else { return }
            self.messageEditPolicy = settings?.editPolicy
            self.hidesLinkPreviews = settings?.hidesPreviews ?? self.hidesLinkPreviews
            self.allowsReadStatus = settings?.allow_read_status == true
            if let settings { self.serverPolicy = settings.policy }
        }
    }

    private func knownLinkPost(for post: ChatPost) -> ChatPost {
        readerPost(for: post) ?? posts.first { $0.id == post.id } ?? replies.first { $0.id == post.id } ?? post
    }

    private func libraryLinkSource(_ post: ChatPost, known: ChatPost) -> ChatPost? {
        guard canBrowseConversationContent(post.channel_id), post.id > 0, post.type != "system",
              !post.hasDeletedSource(in: deletedPostIDs), !known.hasDeletedSource(in: deletedPostIDs),
              post.props?.encrypted != true, known.props?.encrypted != true,
              ChatMessageEditBaseline(post).matchesIdentity(known) else { return nil }
        return post.isNewerRevision(than: known) ? post : known
    }

    func canBrowseLibraryLink(_ entry: ChatLinkLibrary.Entry) -> Bool {
        guard ChatMessageLinks.webURL(entry.rawURL) == entry.destination,
              let current = libraryLinkSource(entry.post, known: knownLinkPost(for: entry.post)) else { return false }
        return entry.post.url_props?.contains { ChatLinkLibrary.matches($0.url, entry.rawURL) } == true
            && current.url_props?.contains { ChatLinkLibrary.matches($0.url, entry.rawURL) } == true
    }

    func libraryLinkIsUnsafe(_ entry: ChatLinkLibrary.Entry) -> Bool {
        entry.post.props?.safe_url == false || knownLinkPost(for: entry.post).props?.safe_url == false
    }

    func canShowLibraryLinkImage(_ entry: ChatLinkLibrary.Entry) -> Bool {
        let known = knownLinkPost(for: entry.post)
        guard let current = libraryLinkSource(entry.post, known: known),
              entry.post.props?.safe_url != false, known.props?.safe_url != false,
              ChatMessageLinks.webURL(entry.rawURL) == entry.destination,
              let imageURL = entry.preview.image, ChatMessageLinks.webURL(imageURL) != nil else { return false }
        let matches = { (preview: ChatLinkPreview) in
            ChatLinkLibrary.matches(preview.url, entry.rawURL) && ChatLinkLibrary.matches(preview.image, imageURL)
        }
        return entry.post.url_props?.contains(where: matches) == true && current.url_props?.contains(where: matches) == true
    }
    func libraryLinkImage(_ entry: ChatLinkLibrary.Entry) async -> NSImage? {
        guard canShowLibraryLinkImage(entry), let api = client, let imageURL = entry.preview.image else { return nil }
        let key = "library-link:\(entry.post.id):\(imageURL)" as NSString
        if let image = thumbnailCache.object(forKey: key) { return image }
        let epoch = connectionGeneration, encryptionEpoch = encryptionGeneration
        let id = UUID(); let task = Task { try await api.linkPreviewImageData(postID: entry.post.id, imageURL: imageURL) }
        libraryLinkImageTasks[id] = task
        defer { libraryLinkImageTasks[id] = nil }
        do {
            let bytes = try await withTaskCancellationHandler(operation: { try await task.value }, onCancel: { task.cancel() })
            guard !Task.isCancelled, connectionGeneration == epoch, encryptionGeneration == encryptionEpoch,
                  canShowLibraryLinkImage(entry),
                  let image = await NativeImagePreview.load(bytes),
                  !Task.isCancelled, connectionGeneration == epoch, encryptionGeneration == encryptionEpoch,
                  canShowLibraryLinkImage(entry) else { return nil }
            thumbnailCache.setObject(image, forKey: key, cost: Int(image.size.width * image.size.height * 4)); return image
        } catch { return nil }
    }

    func linkPreviews(for post: ChatPost) -> [ChatIndexedLinkPreview] {
        guard connected,canRead(post.channel_id),channels.first(where:{ $0.id == post.channel_id })?.encrypted == false,
              !deletedPostIDs.contains(post.id) else { return [] }
        return ChatLinkPreviewPolicy.cards(in:post,hidden:hidesLinkPreviews)
    }

    func linkPreviewImage(for post: ChatPost, preview: ChatLinkPreview) async -> NSImage? {
        await linkPreviewAsset(for: post, preview: preview, asset: .image)
    }
    func linkPreviewFavicon(for post: ChatPost, preview: ChatLinkPreview) async -> NSImage? {
        await linkPreviewAsset(for: post, preview: preview, asset: .favicon)
    }
    /// The archived conversation may be closed, so access follows the archive. A missing picture just leaves the text card.
    func archiveLinkImage(_ post: ChatPost, archive: ChatArchive, preview: ChatLinkPreview) async -> NSImage? {
        func allowed() -> Bool {
            archiveLinkCards(post, archive: archive).contains { $0.preview.url == preview.url && ChatLinkPreviewAsset.image.url(in: $0.preview) == ChatLinkPreviewAsset.image.url(in: preview) }
        }
        guard let api = client, let imageURL = ChatLinkPreviewAsset.image.url(in: preview), ChatMessageLinks.webURL(imageURL) != nil, allowed() else { return nil }
        let expected = connectionGeneration, key = "archive-link:\(post.id):\(imageURL)" as NSString
        if let image = thumbnailCache.object(forKey: key) { return image }
        guard let bytes = try? await api.linkPreviewImageData(postID: post.id, imageURL: imageURL), !Task.isCancelled,
              connectionGeneration == expected, allowed(), let image = await NativeImagePreview.load(bytes, maximumPixelSize: 640),
              !Task.isCancelled, connectionGeneration == expected, allowed() else { return nil }
        thumbnailCache.setObject(image, forKey: key)
        return image
    }
    /// Like ThumbnailRequest, a reconnect retries only the pictures that are missing.
    struct ArchiveThumbnailRequest: Hashable {
        struct Source: Hashable { let account: Int; let archive: Int64; let post: Int64; let epoch: Int }
        let source: Source
        let readGeneration: Int
    }
    /// Nil when this archive or its picture cannot be shown now.
    func archiveThumbnailRequest(_ post: ChatPost, archive: ChatArchive) -> ArchiveThumbnailRequest? {
        guard client != nil, isArchiveImage(post, archive: archive) else { return nil }
        return .init(source: .init(account: connectionGeneration, archive: archive.id, post: post.id, epoch: archiveContentEpoch), readGeneration: thumbnailReadGeneration)
    }
    /// Shares the size limits of the live thumbnails, and is cleared with them when encryption locks.
    func archiveThumbnail(_ post: ChatPost, archive: ChatArchive) async -> NSImage? {
        guard !Task.isCancelled, let api = client, let source = archiveThumbnailRequest(post, archive: archive)?.source else { return nil }
        let cacheKey = AnyHashable(source) as NSObject
        if let image = thumbnailCache.object(forKey: cacheKey) { return image }
        do {
            let bytes: Data
            if let secret = try archiveKey(archive) {
                let id = UUID(), transfer = Task { try await api.encryptedImageData(postID: post.id, key: secret) }
                encryptedPreviewTasks[id] = transfer
                defer { encryptedPreviewTasks[id] = nil }
                bytes = try await withTaskCancellationHandler(operation: { try await transfer.value }, onCancel: { transfer.cancel() })
            } else { bytes = try await api.thumbnail(postID: post.id) }
            guard !Task.isCancelled, archiveThumbnailRequest(post, archive: archive)?.source == source,
                  let thumbnail = await NativeInlineImagePreview.load(bytes),
                  !Task.isCancelled, archiveThumbnailRequest(post, archive: archive)?.source == source else { return nil }
            thumbnailCache.setObject(thumbnail.image, forKey: cacheKey, cost: thumbnail.cost)
            return thumbnail.image
        } catch { return nil }
    }
    private func canLoadLinkPreviewAsset(for post: ChatPost, preview: ChatLinkPreview, asset: ChatLinkPreviewAsset) -> Bool {
        guard let url = asset.url(in: preview), ChatMessageLinks.webURL(url) != nil,
              linkPreviews(for: post).contains(where: { $0.preview.url == preview.url && asset.url(in: $0.preview) == url }) else { return false }
        // A captured row may outlive an edit, safety update, or hidden card.
        // If a canonical timeline/thread record exists, it must still authorize
        // this exact destination and asset, not merely another visible card.
        if let current = posts.first(where: { $0.id == post.id }) ?? replies.first(where: { $0.id == post.id }) {
            return current.channel_id == post.channel_id && linkPreviews(for: current).contains(where: {
                $0.preview.url == preview.url && asset.url(in: $0.preview) == url
            })
        }
        return true
    }
    private func linkPreviewAsset(for post: ChatPost, preview: ChatLinkPreview, asset: ChatLinkPreviewAsset) async -> NSImage? {
        guard let api = client, let imageURL = asset.url(in: preview), canLoadLinkPreviewAsset(for: post, preview: preview, asset: asset) else {
            #if DEBUG
            debugRecordLinkPreview("not_authorized",postID:post.id,asset:asset)
            #endif
            return nil
        }
        let key = "link:\(asset.rawValue):\(post.id):\(imageURL)" as NSString
        if let image = thumbnailCache.object(forKey: key) {
            #if DEBUG
            debugRecordLinkPreview("cache_hit",postID:post.id,asset:asset)
            #endif
            return image
        }
        let expected = connectionGeneration; let expectedEncryption = encryptionGeneration; let revision = linkPreviewGeneration
        #if DEBUG
        debugRecordLinkPreview("start",postID:post.id,asset:asset,revision:revision)
        #endif
        let id = UUID(); let task = Task { try await api.linkPreviewImageData(postID: post.id, imageURL: imageURL) }
        linkPreviewTasks[id] = task
        defer { linkPreviewTasks[id] = nil }
        do {
            let bytes = try await withTaskCancellationHandler(operation: { try await task.value }, onCancel: { task.cancel() })
            #if DEBUG
            debugRecordLinkPreview("transport_return",postID:post.id,asset:asset,revision:revision)
            #endif
            guard !Task.isCancelled, connectionGeneration == expected, encryptionGeneration == expectedEncryption,
                  linkPreviewGeneration == revision, canLoadLinkPreviewAsset(for: post, preview: preview, asset: asset),
                  let image = await NativeImagePreview.load(bytes, maximumPixelSize: asset == .favicon ? 32 : 640),
                  !Task.isCancelled, connectionGeneration == expected, encryptionGeneration == expectedEncryption,
                  linkPreviewGeneration == revision, canLoadLinkPreviewAsset(for: post, preview: preview, asset: asset) else {
                #if DEBUG
                let event:String
                if Task.isCancelled { event = "caller_cancelled" }
                else if connectionGeneration != expected || encryptionGeneration != expectedEncryption || linkPreviewGeneration != revision { event = "stale_scope" }
                else if !canLoadLinkPreviewAsset(for:post,preview:preview,asset:asset) { event = "not_authorized" }
                else { event = "decode_failure" }
                debugRecordLinkPreview(event,postID:post.id,asset:asset,revision:revision)
                #endif
                return nil
            }
            inlinePreviewCacheKeys.add(key)
            thumbnailCache.setObject(image, forKey: key, cost: Int(image.size.width * image.size.height * 4))
            #if DEBUG
            debugRecordLinkPreview("cache_admit",postID:post.id,asset:asset,revision:revision)
            #endif
            return image
        } catch {
            #if DEBUG
            let event = Task.isCancelled ? "caller_cancelled" : (connectionGeneration != expected || encryptionGeneration != expectedEncryption || linkPreviewGeneration != revision) ? "stale_scope" : "transfer_failure"
            debugRecordLinkPreview(event,postID:post.id,asset:asset,revision:revision)
            #endif
            return nil
        }
    }

    func hideLinkPreview(_ post: ChatPost, index: Int) async {
        guard canChangeOwnMessage(post), let api = client,
              let target = linkPreviews(for: post).first(where: { $0.index == index })?.preview.url else { return }
        let generation = connectionGeneration
        let channel = selection
        let identity = ChatMessageEditBaseline(post)
        pendingMessageActions.insert(post.id)
        error = nil
        defer { if connectionGeneration == generation { pendingMessageActions.remove(post.id) } }
        var dispatched = false
        do {
            // The NAS accepts an array index. Resolve it again before hiding the card.
            let key = UUID()
            canonicalReadKeys[post.id] = key
            let fresh = try await api.post(channelID: post.channel_id, postID: post.id,
                                           threadID: post.isReply ? post.thread_id : nil)
            try checkConversationSession(generation)
            guard selection == channel, canInteract, canReadMessageActionSource(post),
                  canonicalReadKeys[post.id] == key, identity.matchesIdentity(fresh) else { throw ChatAPIError.invalidResponse }
            let current = linkPreviews(for: fresh).first { $0.index == index }
            guard current?.preview.url?.utf8.elementsEqual(target.utf8) == true else {
                applyCanonical(fresh, readKey: key)
                error = NativeLocalizedStrings.text("This link preview changed. Review the message before hiding a preview.")
                return
            }
            do {
                try await Self.dispatching(&dispatched) { try await api.hideLinkPreview(postID: post.id, index: index) }
            } catch let failure as ChatAPIError {
                // A lost acknowledgement can follow an applied hide. Read back without resending.
                if dispatched { ChatLog.unconfirmed(failure) }
                guard dispatched, failure.mayHaveAppliedMutation else { throw failure }
            }
            try await confirmMessageChange(post, using: api, generation: generation) { updated in
                guard identity.matchesIdentity(updated), let cards = updated.url_props, cards.indices.contains(index) else { return false }
                return cards[index].url?.utf8.elementsEqual(target.utf8) == true && cards[index].reportedHidden == true
            }
            settleNotice(about: .preview(post.id, index))
        } catch {
            guard connectionGeneration == generation else { return }
            reportOutcome(dispatched ? NativeLocalizedStrings.text("Could not confirm the preview change. Refresh the message before trying again.")
                : Self.refusalMessage(error) ?? NativeLocalizedStrings.text("The preview was not hidden. Try again."), in: post.channel_id, about: .preview(post.id, index))
        }
    }

    func documentKind(_ post:ChatPost)->NativeDocumentKind? { NativeDocumentKind.forAttachment(post.file_props, filename: attachmentName(post)) }
    func canPreviewSearchDocument(_ post:ChatPost) -> Bool {
        canReadSearchResult(post) && !pollContentWasRemoved(post) && ["file","vote"].contains(post.type) && post.file_props != nil
            && post.file_props?.is_image != true && documentKind(post) != nil
    }
    /// Saved, pinned, followed and reminder messages can come from an unlocked encrypted conversation, which search cannot read.
    func canPreviewCollectionDocument(_ post:ChatPost) -> Bool {
        guard connected,post.id > 0,canReadImageSource(post),["file","vote"].contains(post.type),post.file_props != nil,
              post.file_props?.is_image != true,let kind = documentKind(post) else { return false }
        return kind != .quickLook || channels.first(where:{ $0.id == post.channel_id })?.encrypted == false
    }
    private func isCollectionDocument(_ post:ChatPost) -> Bool {
        collectionDocumentSource?.postID == post.id && collectionDocumentSource?.channelID == post.channel_id
    }
    private func isSearchDocument(_ post:ChatPost) -> Bool {
        searchDocumentOwner != nil && searchDocumentSource?.postID == post.id && searchDocumentSource?.channelID == post.channel_id
    }
    func openSearchDocument(_ displayed:ChatPost,owner:UUID,playMedia:Bool = false) {
        guard let post = attachmentInReader(displayed), canPreviewSearchDocument(post) else { return }
        closeDocumentForAnotherAttachment();searchDocumentSource = (post.id,post.channel_id);searchDocumentOwner = owner
        openDocumentPreview(post,playMedia:playMedia)
    }
    func reconcileSearchDocument(owner: UUID, results: [ChatPost]) {
        guard searchDocumentOwner == owner, let displayed = documentPreviewPost else { return }
        guard let current = results.first(where: { $0.id == displayed.id && $0.channel_id == displayed.channel_id }) else {
            closeDocumentPreview()
            return
        }
        if current.isNewerRevision(than: displayed) || documentKind(current) != documentKind(displayed) {
            updateDocumentSource(current)
        }
    }
    func reconcileResultAttachments(_ page: ReadableMessageSearchPage) {
        reconcileDownloadSources(page)
        for session in Array(otherRecordings.values) {
            let post = session.post
            if post.hasDeletedSource(in: page.deletedByChannel[post.channel_id] ?? []) { retireDocument(session) }
            else if let fresh = page.latestRevision(of: post) { updateRecordingSource(session, fresh) }
        }
        if let post = documentPreviewPost {
            if post.hasDeletedSource(in: page.deletedByChannel[post.channel_id] ?? []) { closeDocumentPreview() }
            else if let fresh = page.latestRevision(of: post) { updateDocumentSource(fresh) }
        }
        reconcileGallerySources(page)
        for viewer in originalWindows.values where viewer.archiveID == nil {
            let post = viewer.post
            if post.hasDeletedSource(in: page.deletedByChannel[post.channel_id] ?? []) { viewer.close() }
            else if let fresh = page.latestRevision(of: post) { viewer.updateSource(fresh) }
        }
    }
    func openCollectionDocument(_ displayed:ChatPost,owner:UUID,playMedia:Bool = false) {
        guard let post = attachmentInReader(displayed) else { return }
        if canPreviewSearchDocument(post) { openSearchDocument(post,owner:owner,playMedia:playMedia) }
        else if canPreviewCollectionDocument(post) {
            closeDocumentForAnotherAttachment();collectionDocumentSource = (post.id,post.channel_id)
            openDocumentPreview(post,playMedia:playMedia)
            if documentPreviewPost?.id == post.id { collectionDocumentOwner = owner } else { collectionDocumentSource = nil }
        }
    }
    @discardableResult func jumpFromDocumentPreview()->Bool {
        guard let post = documentPreviewPost,post.id > 0,canPreviewDocument(post) else { return false }
        if searchDocumentOwner != nil && !(isSearchDocument(post) && canPreviewSearchDocument(post)) { return false }
        guard navigateToMessage(channelID:post.channel_id,postID:post.id,threadID:post.isReply ? post.thread_id : nil) else { return false }
        if documentPreviewPost != nil { closeDocumentPreview() }
        return true
    }
    func canPreviewDocument(_ post:ChatPost) -> Bool {
        let search = isSearchDocument(post) && canPreviewSearchDocument(post) || isCollectionDocument(post) && canPreviewCollectionDocument(post)
        return connected && (post.channel_id == selection || search) && canRead(post.channel_id) && (post.type == "file" || ((canReadPoll(post) || search) && post.file_props?.name != nil))
            && post.file_props?.is_image != true && !post.hasDeletedSource(in: deletedPostIDs)
            && documentKind(post) != nil
            && (documentKind(post) != .quickLook || channels.first(where: { $0.id == post.channel_id })?.encrypted == false)
    }
    func recordingIdentity(for displayed: ChatPost) -> AttachmentIdentity? {
        guard let post = attachmentInReader(displayed), samePreviewAttachment(displayed, post),
              documentKind(post) == .audio, canPreviewDocument(post) else { return nil }
        return attachmentIdentity(for: post)
    }

    func savedRecording(_ source: AttachmentIdentity?) -> RecordingProgress? {
        guard let source, let saved = recordingProgress[source.postID], saved.source == source else { return nil }
        return saved
    }

    private func rememberInlineRecording(_ session: DocumentSession) {
        // Also the full player, when it was opened from the card.
        guard let source = session.source, recordingIdentity(for: session.post) == source else { return }
        if case .media(let playback) = session.content {
            recordingProgress[source.postID] = RecordingProgress(source: source, state: playback.retryState, duration: playback.duration)
        } else {
            recordingProgress[source.postID] = RecordingProgress(source: source, state: session.retryState, duration: nil)
        }
    }

    func openDocumentPreview(_ displayed:ChatPost,playMedia:Bool = false,inlineAudio:Bool = false) {
        loadDocumentPreview(displayed, playMedia: playMedia, inlineAudio: inlineAudio)
    }

    private func loadDocumentPreview(_ displayed: ChatPost, playMedia: Bool, inlineAudio: Bool, retrying existing: DocumentSession? = nil, initialVolume: NativeAudioVolume? = nil) {
        guard let post = attachmentInReader(displayed), canPreviewDocument(post),let kind = documentKind(post),let api = client,
              let channel = channels.first(where:{ $0.id == post.channel_id }) else { return }
        if existing == nil {
            collectionDocumentOwner = nil
            if !isCollectionDocument(post) { collectionDocumentSource = nil }
            if !isSearchDocument(post) { searchDocumentOwner = nil; searchDocumentSource = nil }
        }
        let inline = inlineAudio && kind == .audio
        let session: DocumentSession
        if let existing {
            session = existing
            if case .media(let playback) = session.content { session.retryState = playback.retryState }
            if playMedia { session.retryState.shouldPlay = true }
            objectWillChange.send()
            session.dispose()
        } else {
            if let duplicate = otherRecordings[post.id] {
                rememberInlineRecording(duplicate)
                retireDocument(duplicate)
            }
            if let previous = documentSession {
                if inline && previous.inline && previous.post.id != post.id {
                    otherRecordings[previous.post.id] = previous
                } else {
                    rememberInlineRecording(previous)
                    previous.dispose()
                }
            }
            let source = inline ? recordingIdentity(for: post) : nil
            var state = savedRecording(source)?.state ?? .init()
            if let source { recordingProgress.removeValue(forKey: source.postID) }
            state.shouldPlay = playMedia
            if let initialVolume { state.volume = initialVolume }
            session = DocumentSession(post: post, inline: inline, source: source, state: state)
            documentSession = session
            attachmentViewerSelectionID = UUID()
        }
        if existing == nil { closeImageViewer() }
        if playMedia || !inline { pauseRecordings(except: session) }
        let request = UUID()
        session.requestID = request
        session.error = nil
        session.loading = true
        if !inline {
            updateReadingVisibility(active:false,atBottom:false);updateThreadReadingVisibility(active:false,atBottom:false)
        }
        let expected = connectionGeneration,expectedEncryption = encryptionGeneration
        // Unlocking says nothing about a file in an ordinary conversation.
        @MainActor func keyIsCurrent() -> Bool { !channel.encrypted || encryptionGeneration == expectedEncryption }
        session.task = Task { [weak self] in
            guard let self else { return }
            defer {
                if session.requestID == request {
                    self.objectWillChange.send()
                    session.loading = false
                    session.task = nil
                }
            }
            do {
                let filename = NativeDocumentKind.previewFilename(self.attachmentName(post), file: post.file_props)
                if kind.isMedia, !channel.encrypted, let byteCount = post.file_props?.size, byteCount > 0 {
                    do {
                        let sequential = ChatSequentialMediaRead(total: byteCount) { [weak session] in
                            Task { @MainActor in
                                guard let session, session.requestID == request, case .media(let player) = session.content else { return }
                                player.reportFailure()
                            }
                        }
                        session.sequentialMedia = sequential
                        let playback = try await NativeMediaPlayback.stream(kind: kind, filename: filename, byteCount: byteCount, sequential: sequential) { [weak self, weak session] range in
                            guard let self, let session else { throw CancellationError() }
                            @MainActor func checkAccess() throws {
                                guard !Task.isCancelled, session.requestID == request,
                                      self.connectionGeneration == expected,
                                      self.canPreviewDocument(post), self.channels.first(where: { $0.id == post.channel_id })?.encrypted == false
                                else { throw CancellationError() }
                            }
                            try checkAccess()
                            let bytes = try await api.mediaRangeData(postID: post.id, range: range, sequential: sequential)
                            try checkAccess()
                            return bytes
                        }
                        if let failure = sequential.terminalError { playback.dispose(); throw failure }
                        guard !Task.isCancelled, session.requestID == request,
                              self.connectionGeneration == expected,
                              self.canPreviewDocument(post) else { playback.dispose(); return }
                        session.content = .media(playback)
                        self.keepOnePlaying(playback, session)
                        playback.restore(session.retryState)
                        return
                    } catch ChatMediaRangeReadError.unsupported {
                        // A file type the resource loader cannot identify still gets a bounded local preview.
                        try Task.checkCancellation()
                    }
                }
                // A complete local preview must fit in memory.
                guard (post.file_props?.size ?? 0) <= Int64(kind.limit + (channel.encrypted ? 40 : 0)) else {
                    throw ChatTransferError(interfaceKey:"This attachment is too large to preview. Save the original to open it.")
                }
                let key = channel.encrypted ? try self.encryption.key(for:channel) : nil
                let bytes = try await api.documentPreviewData(postID:post.id,maximumBytes:kind.limit,decryptionKey:key)
                try Task.checkCancellation()
                guard session.requestID == request,self.connectionGeneration == expected,keyIsCurrent(),
                      self.canPreviewDocument(post),self.channels.first(where:{ $0.id == post.channel_id })?.channel_key_enc == channel.channel_key_enc else { return }
                let content = try await NativeDocumentContent.load(bytes,kind:kind,filename:filename,isSnippet:post.file_props?.is_snippet == true)
                guard !Task.isCancelled,session.requestID == request,self.connectionGeneration == expected,keyIsCurrent(),
                      self.canPreviewDocument(post),self.channels.first(where:{ $0.id == post.channel_id })?.channel_key_enc == channel.channel_key_enc else { content.dispose();return }
                session.content = content
                if case .media(let media) = content { self.keepOnePlaying(media, session); media.restore(session.retryState) }
            } catch {
                guard !Task.isCancelled,session.requestID == request,self.connectionGeneration == expected,keyIsCurrent() else { return }
                session.sequentialMedia?.cancel()
                session.sequentialMedia = nil
                session.error = (error as? ChatTransferError)?.errorDescription ?? NativeLocalizedStrings.text("Could not load this attachment. Try again, or save the original.")
            }
        }
    }
    /// Two recordings, or a recording and a video, never sound together. The others keep their place.
    func pauseRecordings(except playing: DocumentSession? = nil) {
        for session in [documentSession].compactMap({ $0 }) + otherRecordings.values where session !== playing {
            session.retryState.shouldPlay = false
            if case .media(let playback) = session.content { playback.pause() }
        }
    }
    private func keepOnePlaying(_ playback: NativeMediaPlayback, _ session: DocumentSession) {
        playback.onPlay = { [weak self, weak session] in if let session { self?.pauseRecordings(except: session) } }
    }
    private func recordingSession(_ id: Int64) -> DocumentSession? {
        if inlineAudioPostID == id { return documentSession }
        return otherRecordings[id]
    }

    func inlineRecording(postID: Int64, ownerID: UUID) -> DocumentSession? {
        guard let session = recordingSession(postID), session.owner == ownerID else { return nil }
        return session
    }

    func ownsInlineAudio(postID: Int64, ownerID: UUID) -> Bool {
        inlineRecording(postID: postID, ownerID: ownerID) != nil
    }

    var pendingAudioVolume: NativeAudioVolume { documentSession?.retryState.volume ?? NativeAudioVolume() }

    func setPendingAudioVolume(_ volume: NativeAudioVolume, postID: Int64, ownerID: UUID?) {
        guard let session = recordingSession(postID), session.owner == ownerID else { return }
        objectWillChange.send()
        session.retryState.volume = volume
        if case .media(let playback) = session.content { playback.applyVolume(volume) }
    }

    func openInlineAudio(_ displayed: ChatPost, ownerID: UUID? = nil, initialVolume: NativeAudioVolume? = nil) {
        guard let post = attachmentInReader(displayed), documentKind(post) == .audio, canPreviewDocument(post) else { return }
        if let stale = recordingSession(post.id), stale.source != recordingIdentity(for: post) { retireDocument(stale) }
        if let session = recordingSession(post.id) {
            objectWillChange.send()
            session.owner = ownerID
            if let initialVolume { setPendingAudioVolume(initialVolume, postID: post.id, ownerID: ownerID) }
            if session.error != nil { retryDocument(session, requestPlayback: true) }
            else if case .media(let playback) = session.content {
                if playback.failure != nil { retryDocument(session, requestPlayback: true) }
                else if playback.player.rate == 0 { playback.togglePlayback() }
            }
            return
        }
        loadDocumentPreview(post, playMedia: true, inlineAudio: true, initialVolume: initialVolume)
        documentSession?.owner = ownerID
    }

    var playingInlineAudioPostIDs: Set<Int64> {
        Set(([documentSession].compactMap { $0 } + otherRecordings.values).filter { $0.inline && ($0.loading || $0.isPlaying) }.map(\.post.id))
    }
    func closeInlineAudio(postID: Int64, ownerID: UUID) {
        guard let session = inlineRecording(postID: postID, ownerID: ownerID) else { return }
        rememberInlineRecording(session)
        retireDocument(session)
    }

    func expandInlineAudio(_ session: DocumentSession) {
        guard session.inline, recordingSession(session.post.id) === session else { return }
        if documentSession !== session {
            if let current = documentSession {
                if current.inline { otherRecordings[current.post.id] = current }
                else { rememberInlineRecording(current); retireDocument(current) }
            }
            otherRecordings[session.post.id] = nil
            documentSession = session
            attachmentViewerSelectionID = UUID()
        }
        objectWillChange.send()
        session.inline = false
        session.owner = nil
        // The controls of any other recording are now behind this player.
        pauseRecordings(except: session)
        updateReadingVisibility(active: false, atBottom: false)
        updateThreadReadingVisibility(active: false, atBottom: false)
    }

    func expandInlineAudio() {
        if let documentSession { expandInlineAudio(documentSession) }
    }

    func retryDocument(_ session: DocumentSession, requestPlayback: Bool = false) {
        guard session === documentSession || otherRecordings[session.post.id] === session else { return }
        loadDocumentPreview(session.post, playMedia: requestPlayback, inlineAudio: session.inline, retrying: session)
    }

    func retryDocumentPreview(requestPlayback: Bool = false) {
        if let documentSession { retryDocument(documentSession, requestPlayback: requestPlayback) }
    }

    func retireDocument(_ session: DocumentSession) {
        if documentSession === session {
            collectionDocumentOwner = nil
            collectionDocumentSource = nil
            searchDocumentOwner = nil
            searchDocumentSource = nil
            documentSession = nil
        } else if otherRecordings[session.post.id] === session {
            objectWillChange.send()
            otherRecordings[session.post.id] = nil
        } else { return }
        session.dispose()
    }

    func closeDocumentPreview() {
        guard let documentSession else { return }
        // The card still shows the place after its full player is closed.
        if !documentSession.inline { rememberInlineRecording(documentSession) }
        retireDocument(documentSession)
    }
    /// A picture or another file opens over the conversation. A recording waits for it with its place, volume and speed.
    private func closeDocumentForAnotherAttachment() {
        if let documentSession { rememberInlineRecording(documentSession) }
        closeDocumentPreview()
        pauseRecordings()
    }

    private func retireOtherRecordings(where matches: (ChatPost) -> Bool = { _ in true }) {
        for session in Array(otherRecordings.values) where matches(session.post) { retireDocument(session) }
    }

    var imageViewerPosition: Int? { imageViewerPost.flatMap { post in imageViewerPosts.firstIndex(where: { $0.id == post.id }).map { $0 + 1 } } }
    var imageViewerCount: Int { imageViewerPosts.count }
    func imageGalleryContainsSource(postID:Int64,channelID:Int64)->Bool { imageViewerPosts.contains { $0.id == postID && $0.channel_id == channelID } }

    private typealias AttachmentViewer = (post: ChatPost, selectionID: UUID, galleryRequest: UUID?)
    // A retry or full-size transfer still belongs to the open attachment.
    private(set) var attachmentViewerSelectionID = UUID()
    private var attachmentMetadataRevision = UUID()
    private var openAttachmentViewer: AttachmentViewer? {
        if let post = imageViewerPost { return (post, attachmentViewerSelectionID, imageHistoryRequestID) }
        if let post = documentPreviewPost { return (post, attachmentViewerSelectionID, nil) }
        return nil
    }

    private func isViewerReplyParent(_ id: Int64, channelID: Int64) -> Bool {
        guard let post = openAttachmentViewer?.post else { return false }
        return post.channel_id == channelID && post.isReply && post.thread_id == id
    }

    private func dismissAttachmentViewer(selectionID: UUID) {
        guard openAttachmentViewer?.selectionID == selectionID else { return }
        if imageViewerPost != nil { closeImageViewer() }
        else { closeDocumentPreview() }
    }

    private func revalidateAttachmentViewer(_ viewer: AttachmentViewer, verifiedRoot: ChatPost?, api: ChatAPIClient, generation expected: Int) async {
        func isCurrent() -> Bool {
            generation == expected && !Task.isCancelled && openAttachmentViewer?.selectionID == viewer.selectionID
        }
        guard isCurrent() else { return }
        let metadataRevision = attachmentMetadataRevision
        let post = viewer.post
        do {
            let exact: ChatPost?
            if post.isReply, let rootID = post.thread_id {
                // Files can display a reply without its thread open. A cached reply
                // may still be returned after its parent disappears.
                if verifiedRoot?.id != rootID || verifiedRoot?.channel_id != post.channel_id {
                    let historyKey = beginHistoryRead()
                    defer { historyReadUpdates[historyKey] = nil }
                    let priorRead = canonicalReadKeys[rootID]
                    let snapshot: ChatPost?
                    do {
                        snapshot = try await api.exactContextPost(channelID: post.channel_id, postID: rootID, requiresRoot: true)
                    } catch ChatAPIError.invalidResponse {
                        guard isCurrent() else { return }
                        error = ChatAPIError.invalidResponse.errorDescription
                        return
                    }
                    guard isCurrent() else { return }
                    let update = historyReadUpdates[historyKey]?[rootID]
                    // A newer outstanding read can still establish the parent's state.
                    guard update != nil || canonicalReadKeys[rootID] == priorRead else { return }
                    guard let parent = update ?? snapshot, (parent.delete_at ?? 0) == 0 else {
                        applyPostDeletion(postID: rootID, channelID: post.channel_id, rootID: nil)
                        error = NativeLocalizedStrings.text("Message no longer available")
                        return
                    }
                }
                exact = try await api.threadWindow(channelID: post.channel_id, rootID: rootID, postID: post.id, previous: 0, next: 0).first
            } else {
                exact = try await api.exactContextPost(channelID: post.channel_id, postID: post.id, requiresRoot: true)
            }
            guard isCurrent() else { return }
            // A live read that completed during this request owns its newer metadata.
            if attachmentMetadataRevision == metadataRevision {
                guard let fresh = exact, !fresh.hasDeletedSource(in: deletedPostIDs), canRead(post.channel_id) else {
                    dismissAttachmentViewer(selectionID: viewer.selectionID)
                    error = NativeLocalizedStrings.text("Message no longer available")
                    return
                }
                guard samePreviewAttachment(post, fresh) else {
                    dismissAttachmentViewer(selectionID: viewer.selectionID)
                    error = NativeLocalizedStrings.text("The file or its access changed. Refresh and review it again.")
                    return
                }
                if imageViewerPost != nil { updateGallerySource(fresh) }
                else { updateDocumentSource(fresh) }
            }
            // Refresh the arrows in this conversation or thread. A later page
            // request or an outstanding Next/Previous action owns its result.
            if isCurrent(), imageHistoryChannelID == post.channel_id,
               imageHistoryRequestID == viewer.galleryRequest, !(imageHistoryLoading && imageHistoryAdvanceFrom != nil) {
                loadImageHistory(.around)
            }
        } catch {
            guard isCurrent() else { return }
            if !ChatReadReceiptRetry.isTransient(error) { dismissAttachmentViewer(selectionID: viewer.selectionID) }
            self.error = (error as? LocalizedError)?.errorDescription ?? NativeLocalizedStrings.text("Could not load messages.")
        }
    }

    private func readerPost(for post: ChatPost) -> ChatPost? {
        let row = (post.isReply ? replies : posts).first { $0.id == post.id && $0.channel_id == post.channel_id }
        guard let root = threadRoot, root.id == post.id, root.channel_id == post.channel_id else { return row }
        if let row, !root.isDeletedPoll, !root.hasDeletedSource(in: deletedPostIDs),
           row.isDeletedPoll || row.hasDeletedSource(in: deletedPostIDs) || row.isNewerRevision(than: root) { return row }
        return root
    }

    private func samePreviewAttachment(_ displayed: ChatPost, _ fresh: ChatPost) -> Bool {
        guard let old = displayed.file_props, let file = fresh.file_props else { return false }
        if let previousID = old.id, let currentID = file.id, previousID != currentID { return false }
        if let previousSize = old.image, let currentSize = file.image, previousSize != currentSize { return false }
        if let previousType = old.mediaType, let currentType = file.mediaType, previousType != currentType { return false }
        return ChatMessageEditBaseline(displayed).matchesIdentity(fresh) && (fresh.delete_at ?? 0) == 0
            && old.name == file.name && old.size == file.size
            && (old.is_image == true) == (file.is_image == true) && (old.is_snippet == true) == (file.is_snippet == true)
    }

    private func reconcileReaderDocument() {
        for session in Array(otherRecordings.values) {
            if let known = readerPost(for: session.post) { updateRecordingSource(session, known) }
        }
        guard let displayed = documentPreviewPost, let known = readerPost(for: displayed) else { return }
        guard !known.hasDeletedSource(in: deletedPostIDs), attachmentMatchesRevision(displayed, known) else {
            closeDocumentPreview()
            return
        }
        if !displayed.isNewerRevision(than: known),
           known.isNewerRevision(than: displayed) || !known.message.utf8.elementsEqual(displayed.message.utf8)
                || documentKind(known) != documentKind(displayed) {
            updateDocumentSource(known)
        }
    }

    private func updateRecordingSource(_ session: DocumentSession, _ post: ChatPost) {
        if !post.hasDeletedSource(in: deletedPostIDs), session.post.isNewerRevision(than: post) { return }
        guard attachmentMatchesRevision(session.post, post), canPreviewDocument(post) else { retireDocument(session); return }
        session.post = post
    }

    private func updateDocumentSource(_ post: ChatPost) {
        if let session = otherRecordings[post.id], session.post.channel_id == post.channel_id {
            updateRecordingSource(session, post)
        }
        guard let displayed = documentPreviewPost, displayed.id == post.id, displayed.channel_id == post.channel_id else { return }
        if !post.isDeletedPoll, !post.hasDeletedSource(in: deletedPostIDs), displayed.isNewerRevision(than: post) { return }
        guard attachmentMatchesRevision(displayed, post), canPreviewDocument(post) else { closeDocumentPreview(); return }
        attachmentMetadataRevision = UUID()
        objectWillChange.send()
        documentSession?.post = post
    }

    private func removedFromGallery(_ post: ChatPost) -> Bool {
        post.isDeletedPoll || post.hasDeletedSource(in: galleryDeletedByChannel[post.channel_id] ?? [])
    }

    private func reconcileGallerySources(_ page: ReadableMessageSearchPage) {
        guard let displayed = imageViewerPost else { return }
        if !page.deletedByChannel.isEmpty {
            galleryDeletedByChannel.merge(page.deletedByChannel) { $0.union($1) }
            guard !removedFromGallery(displayed) else { closeImageViewer(); return }
            imageViewerPosts.removeAll(where: removedFromGallery)
            imageHistoryArrivals = imageHistoryArrivals.filter { !removedFromGallery($0.value) }
        }
        for post in imageViewerPosts {
            if let latest = page.latestRevision(of: post) { updateGallerySource(latest) }
        }
    }

    private func updateGallerySource(_ post: ChatPost) {
        guard let index = imageViewerPosts.firstIndex(where: { $0.id == post.id && $0.channel_id == post.channel_id }) else { return }
        let previous = imageViewerPosts[index]
        if !post.isDeletedPoll, (post.delete_at ?? 0) == 0, previous.isNewerRevision(than: post) { return }
        let selected = imageViewerPost?.id == previous.id && imageViewerPost?.channel_id == previous.channel_id
        let sameMessage = ChatMessageEditBaseline(previous).matchesIdentity(post)
        guard sameMessage, post.file_props?.is_image == true, !removedFromGallery(post) else {
            if selected { closeImageViewer(); return }
            if !sameMessage { galleryDeletedByChannel[previous.channel_id, default: []].insert(previous.id) }
            imageViewerPosts.remove(at: index)
            imageViewerUpdates[previous.id] = post
            imageHistoryArrivals[previous.id] = nil
            return
        }
        if selected, let displayed = imageViewerPost {
            guard samePreviewAttachment(displayed, post) else {
                closeImageViewer()
                return
            }
            attachmentMetadataRevision = UUID()
            imageViewerPost = post
        }
        imageViewerPosts[index] = post
        imageViewerUpdates[post.id] = post
    }

    private func receiveGalleryImage(_ post: ChatPost) {
        guard imageHistoryChannelID == post.channel_id else { return }
        let inScope = imageHistoryThreadID.map { post.isReply && post.thread_id == $0 } ?? !post.isReply
        guard inScope, post.type == "file", post.file_props?.is_image == true, (post.delete_at ?? 0) == 0 else {
            imageHistoryArrivals[post.id] = nil
            return
        }
        guard !imageGalleryContainsSource(postID: post.id, channelID: post.channel_id) else { return }
        if imageHistoryLoading { imageHistoryArrivals[post.id] = post }
        else { mergeGalleryArrivals([post]) }
    }

    private func mergeGalleryArrivals(_ arrivals: [ChatPost]) {
        guard imageHistoryHasWindow, !arrivals.isEmpty, let refreshed = refreshedGalleryPage(arrivals), let first = imageViewerPosts.first, let last = imageViewerPosts.last else { return }
        // A distant live image must not jump across a still-unread page.
        let reachable = refreshed.filter { (!imageHistoryHasOlder || $0.id >= first.id) && (!imageHistoryHasNewer || $0.id <= last.id) }
        guard !reachable.isEmpty, let current = imageViewerPost else { return }
        let merged = ChatTimeline.merge(imageViewerPosts, reachable, excluding: deletedPostIDs)
        guard let index = merged.firstIndex(where: { $0.id == current.id }) else { return }
        // Keep every page the reader requested. Limit passive growth on either
        // end to the same distance as a centered request from the current image.
        let limit = ChatImageHistoryPage.neighborLimit
        let lower = min(first.id, merged[max(0, index - limit)].id)
        let upper = max(last.id, merged[min(merged.count - 1, index + limit)].id)
        if let oldest = merged.first, oldest.id < lower { imageHistoryHasOlder = true }
        if let newest = merged.last, newest.id > upper { imageHistoryHasNewer = true }
        imageViewerPosts = merged.filter { (lower...upper).contains($0.id) }
    }

    // Paged results can contain an older copy of a post already reread after an edit.
    private func refreshedGalleryPage(_ posts: [ChatPost]) -> [ChatPost]? {
        var page = posts.filter { !removedFromGallery($0) }
        for index in page.indices {
            let candidate = page[index]
            let edit = imageViewerUpdates[candidate.id]
            guard let known = edit ?? imageViewerPost, known.id == candidate.id, known.channel_id == candidate.channel_id else { continue }
            if candidate.isNewerRevision(than: known) {
                imageViewerUpdates[candidate.id] = candidate
                updateGallerySource(candidate)
                guard imageViewerPost != nil else { return nil }
            } else if edit != nil || known.isNewerRevision(than: candidate) {
                page[index] = known
            }
        }
        return page.filter { $0.file_props?.is_image == true && !removedFromGallery($0) }
    }
    private func canRequestImagePage(_ direction: ChatImageHistoryDirection) -> Bool {
        !imageHistoryLoading || (imageHistoryChannelID != nil && imageHistoryRetryDirection == direction && imageHistoryAdvanceFrom == nil)
    }

    private var canRequestNextLibraryImage: Bool {
        imageLibraryHasMore && (!imageHistoryLoading || imageHistoryAdvanceFrom == nil)
    }

    var canViewPreviousImage: Bool { (imageViewerPosition ?? 1) > 1 || (imageHistoryHasOlder && canRequestImagePage(.older)) }
    var canViewNextImage: Bool { (imageViewerPosition ?? 0) < imageViewerPosts.count || (imageHistoryHasNewer && canRequestImagePage(.newer)) || canRequestNextLibraryImage }

    func canReadPollAttachment(_ post: ChatPost) -> Bool {
        canReadPoll(post) && post.file_props?.name != nil && !post.hasDeletedSource(in: deletedPostIDs)
    }
    func openPollImage(_ displayed:ChatPost) {
        guard let post = attachmentInReader(displayed), canReadPollAttachment(post), post.file_props?.is_image == true else { return }
        closeDocumentForAnotherAttachment();closeImageViewer();imageViewerPosts = [post];loadViewerImage(post)
    }
    func releasePollAttachmentPresentation(_ owner:UUID) {
        guard pollAttachmentOwner == owner else { return }
        closeDocumentPreview();closeImageViewer();pollAttachmentOwner = nil
    }
    func canOpenTimelineImage(_ post: ChatPost) -> Bool {
        currentTimelineImage(for: post) != nil
    }

    private func currentTimelineImage(for displayed: ChatPost) -> ChatPost? {
        guard displayed.channel_id == selection, displayed.type == "file", displayed.file_props?.is_image == true,
              canReadImageSource(displayed),
              let current = timelineImageSource(for: displayed).first(where: { $0.id == displayed.id }),
              samePreviewAttachment(displayed, current) else { return nil }
        return current
    }

    private func timelineImageSource(for post: ChatPost) -> [ChatPost] {
        // Navigate only the current presentation; do not silently mix thread and main histories.
        if post.isReply, threadRoot != nil { return replies }
        // Both readers show the message that started the thread. A quoted photo can belong to neither.
        if posts.contains(where: { $0.id == post.id }) { return posts }
        return threadRoot.map { $0.id == post.id ? [$0] : [] } ?? posts
    }

    func openImage(_ displayed: ChatPost) {
        guard let post = currentTimelineImage(for: displayed) else { return }
        presentTimelineImage(post, nearby: timelineImageSource(for: post))
    }

    private func presentTimelineImage(_ post: ChatPost, nearby: [ChatPost]) {
        closeDocumentForAnotherAttachment()
        closeImageViewer()
        imageViewerPosts = ChatTimeline.merge([], nearby.filter {
            $0.channel_id == post.channel_id && $0.type == "file" && $0.file_props?.is_image == true
                && !$0.hasDeletedSource(in: deletedPostIDs)
        })
        loadViewerImage(post)
        // Only page the gallery when the photo belongs to this reader's history.
        // A quoted image can be outside the current thread, or be its root.
        let imageThreadID = post.isReply ? post.thread_id : nil
        if imageThreadID == nil ? posts.contains(where: { $0.id == post.id }) : threadRoot?.id == imageThreadID {
            imageHistoryChannelID = post.channel_id;imageHistoryThreadID = imageThreadID
            loadImageHistory(.around)
        }
    }

    /// Explicit search-result context; never mix results into the loaded timeline gallery.
    func canSearchConversation(_ channelID: Int64) -> Bool {
        channels.first(where: { $0.id == channelID }).map { $0.supportsSearchSuggestion && canRead($0) } ?? false
    }

    var readableSearchChannelIDs: [Int64] {
        guard connected else { return [] }
        return Set(channels.lazy.filter { $0.supportsSearchSuggestion && self.canRead($0) }.map(\.id)).sorted()
    }

    func globalSearchTotal(for query: ChatSearchQuery, in channelIDs: [Int64], upperBound: Int) async throws -> Int {
        guard let client, !channelIDs.isEmpty, query.filters.channelIDs.isEmpty else { throw ChatAPIError.unsupportedAPI }
        let account = accountGeneration
        func checkScope() throws {
            try checkConversationSession(account)
            guard channelIDs == readableSearchChannelIDs else { throw CancellationError() }
        }
        try checkScope()
        var total = 0
        let batchSize = ChatSearchFilters.maximumIDsPerFilter
        for start in stride(from: 0, to: channelIDs.count, by: batchSize) {
            var filters = query.filters
            filters.channelIDs = Array(channelIDs[start..<min(start + batchSize, channelIDs.count)])
            let page = try await client.searchMessages(query: query.keyword, channelID: nil, filters: filters, limit: 1)
            try checkScope()
            guard let count = page.total, count >= 0, upperBound >= total,
                  count <= upperBound - total, page.search_results.count == min(count, 1),
                  page.search_results.allSatisfy({ filters.channelIDs.contains($0.channel_id) && canReadSearchResult($0) }) else {
                throw ChatAPIError.invalidResponse
            }
            total += count
        }
        return total
    }

    func readableMessageSearchPage(query: String, channelID: Int64?, offset: Int, hashtag: String?,
                                   filters: ChatSearchFilters) async throws -> ReadableMessageSearchPage {
        // Explicit in: operators replace the default conversation in the NAS search request.
        let ids = Set(filters.channelIDs.isEmpty ? [channelID].compactMap { $0 } : filters.channelIDs)
        guard ids.allSatisfy(canSearchConversation) else { throw ChatAPIError.unsupportedAPI }
        if ids.isEmpty, connected, client != nil, !channels.contains(where: { $0.supportsSearchSuggestion && canRead($0) }) {
            try Task.checkCancellation()
            return ReadableMessageSearchPage(scopedPosts: [], position: .init(start: offset, total: 0))
        }
        let page = try await searchMessages(query: query, channelID: channelID, offset: offset, hashtag: hashtag, filters: filters)
        guard ids.allSatisfy(canSearchConversation) else { throw CancellationError() }
        guard page.search_results.count <= 25 else { throw ChatAPIError.invalidResponse }
        let scoped = page.search_results.filter {
            (ids.isEmpty || ids.contains($0.channel_id)) && canSearchConversation($0.channel_id)
        }
        let position = ChatSearchPagePosition(start: offset, returned: page.search_results.count, total: page.total)
        let readable = ReadableMessageSearchPage(scopedPosts: scoped, position: position, knownDeletedIDs: deletedPostIDs)
        reconcileResultAttachments(readable)
        return readable
    }

    func canReadSearchResult(_ post:ChatPost) -> Bool {
        connected && post.id > 0 && !post.hasDeletedSource(in: deletedPostIDs)
            && canSearchConversation(post.channel_id)
    }
    func canReadSearchImage(_ post:ChatPost) -> Bool {
        canReadSearchResult(post) && !pollContentWasRemoved(post) && ["file","vote"].contains(post.type) && post.file_props?.is_image == true
    }
    func canReadCollectionImage(_ post:ChatPost) -> Bool {
        connected && post.id > 0 && canReadImageSource(post) && ["file","vote"].contains(post.type) && post.file_props?.is_image == true
    }
    private func canNavigateSearchImage(_ candidate: ChatPost, displaying current: ChatPost, inCollection: Bool) -> Bool {
        // A poll attachment can open directly, but mixed-result arrows only visit file messages.
        (inCollection ? canReadCollectionImage(candidate) : canReadSearchImage(candidate)) && (candidate.type == "file" ||
            (candidate.id == current.id && candidate.channel_id == current.channel_id))
    }

    private func attachmentInReader(_ source: ChatPost) -> ChatPost? {
        guard let known = readerPost(for: source) else { return source }
        guard !known.hasDeletedSource(in: deletedPostIDs) else { return nil }
        guard attachmentMatchesRevision(source, known) else { return nil }
        return known.isNewerRevision(than: source) ? known : source
    }

    private func selectedCollectionPhoto(_ displayed: ChatPost, in context: [ChatPost]) -> ChatPost? {
        let matches = context.filter { $0.id == displayed.id }
        guard matches.count == 1, let row = matches.first, canReadImageSource(displayed),
              samePreviewAttachment(displayed, row) else { return nil }
        let latest = displayed.isNewerRevision(than: row) ? displayed : row
        guard let source = attachmentInReader(latest), samePreviewAttachment(displayed, source) else { return nil }
        return source
    }

    func openSearchImage(_ post:ChatPost,context:[ChatPost],owner:UUID,inCollection:Bool = false,hasMore:Bool = false,loadMore:(() async throws -> ChatLibraryImagePage)? = nil) {
        guard let source = selectedCollectionPhoto(post, in: context), inCollection ? canReadCollectionImage(source) : canReadSearchImage(source) else { return }
        var seen = Set<Int64>()
        let images = context.filter { canNavigateSearchImage($0, displaying: source, inCollection: inCollection) && seen.insert($0.id).inserted }
        closeDocumentForAnotherAttachment();closeImageViewer();searchImageOwner = owner;searchImageInCollection = inCollection;imageViewerPosts = images
        imageLibraryLoader = loadMore;imageLibraryHasMore = hasMore && loadMore != nil;loadViewerImage(source)
    }
    func openLibraryImage(_ post: ChatPost, context: [ChatPost], hasMore: Bool = false, loadMore: (() async throws -> ChatLibraryImagePage)? = nil) {
        guard post.channel_id == selection, canBrowsePinsAndFiles(post.channel_id),
              let source = selectedCollectionPhoto(post, in: context),
              source.type == "file", source.file_props?.is_image == true else { return }
        let images = context.filter {
            $0.channel_id == post.channel_id && $0.type == "file" && $0.file_props?.is_image == true
                && !$0.hasDeletedSource(in: deletedPostIDs)
        }
        closeDocumentForAnotherAttachment()
        closeImageViewer()
        imageViewerPosts = images
        imageLibraryLoader = loadMore;imageLibraryHasMore = hasMore && loadMore != nil
        loadViewerImage(source)
    }

    func moveViewerImage(by offset: Int) {
        guard offset == -1 || offset == 1, let position = imageViewerPosition else { return }
        let index = position - 1 + offset
        let direction: ChatImageHistoryDirection = offset < 0 ? .older : .newer
        let hasMore = offset < 0 ? imageHistoryHasOlder : imageHistoryHasNewer
        guard imageViewerPosts.indices.contains(index) else {
            if offset > 0 && canRequestNextLibraryImage {
                if imageHistoryLoading { imageHistoryAdvanceFrom = imageViewerPost?.id }
                else { loadMoreLibraryImages() }
                return
            }
            guard hasMore,canRequestImagePage(direction) else { return }
            if imageHistoryLoading { imageHistoryAdvanceFrom = imageViewerPost?.id }
            else { loadImageHistory(direction) }
            return
        }
        // Keep fetching metadata, but a newer choice owns the displayed image.
        if imageHistoryAdvanceFrom != nil || (imageHistoryChannelID != nil && imageHistoryRetryDirection != .around) { imageHistoryError = nil }
        imageHistoryAdvanceFrom = nil
        loadViewerImage(imageViewerPosts[index])
        let reachedEdge = index == (offset < 0 ? 0 : imageViewerPosts.count - 1)
        let fetchingOtherEdge = imageHistoryRetryDirection != .around && imageHistoryRetryDirection != direction
        if hasMore,reachedEdge,(!imageHistoryLoading || fetchingOtherEdge) {
            loadImageHistory(direction,advance:false)
        }
    }

    func retryImageHistory() {
        guard !imageHistoryLoading, imageHistoryError != nil else { return }
        if imageLibraryLoader != nil { loadMoreLibraryImages() }
        else { loadImageHistory(imageHistoryRetryDirection,advance:imageHistoryAdvanceFrom != nil) }
    }

    private func loadMoreLibraryImages() {
        guard let loader = imageLibraryLoader,let current = imageViewerPost,(searchImageOwner != nil || current.channel_id == selection),canRead(current.channel_id) else { return }
        let key = UUID(),epoch = connectionGeneration,envelope = channels.first(where:{ $0.id == current.channel_id })?.channel_key_enc
        let owner = searchImageOwner,originSelection = selection
        imageHistoryAdvanceFrom = current.id
        imageHistoryTask?.cancel();imageHistoryRequestID = key;imageHistoryLoading = true;imageHistoryError = nil
        imageHistoryTask = Task { [weak self] in
            guard let self else { return }
            defer { if self.imageHistoryRequestID == key { self.imageHistoryLoading = false;self.imageHistoryTask = nil } }
            do {
                var previousCursor: Int?
                while true {
                    let page = try await loader()
                    guard !Task.isCancelled,self.connectionGeneration == epoch,self.imageHistoryRequestID == key,
                          self.selection == originSelection,self.searchImageOwner == owner,let displayed = self.imageViewerPost,
                          self.channels.first(where:{ $0.id == current.channel_id })?.channel_key_enc == envelope,self.canRead(current.channel_id) else { return }
                    if page.hasMore,let previousCursor,page.cursor <= previousCursor { throw ChatAPIError.invalidResponse }
                    previousCursor = page.cursor
                    var seen = Set<Int64>()
                    let images = page.posts.filter {
                        (owner != nil ? self.canNavigateSearchImage($0, displaying: displayed, inCollection: self.searchImageInCollection) : $0.channel_id == current.channel_id && $0.type == "file") && $0.file_props?.is_image == true
                            && !$0.hasDeletedSource(in: self.deletedPostIDs) && seen.insert($0.id).inserted
                    }
                    guard let refreshed = self.refreshedGalleryPage(images) else { return }
                    self.imageViewerPosts = refreshed
                    self.imageLibraryHasMore = page.hasMore
                    guard let index = self.imageViewerPosts.firstIndex(where:{$0.id == displayed.id && $0.channel_id == displayed.channel_id}) else { self.closeImageViewer();return }
                    guard self.imageHistoryAdvanceFrom == displayed.id else { return }
                    if self.imageViewerPosts.indices.contains(index + 1) { self.loadViewerImage(self.imageViewerPosts[index + 1]);return }
                    if !page.hasMore { return }
                    // Mixed file pages may contain no image. Advance raw source
                    // pages until an image or exhaustion, with cancellation and
                    // cursor progress checks on every response.
                }
            } catch {
                guard !Task.isCancelled,self.connectionGeneration == epoch,self.imageHistoryRequestID == key,
                      let displayed = self.imageViewerPost,self.imageHistoryAdvanceFrom == displayed.id else { return }
                self.imageHistoryError = "More images could not be loaded. Your current image is still available."
            }
        }
    }

    private func loadImageHistory(_ direction: ChatImageHistoryDirection, advance: Bool = true) {
        guard let api = client, let channelID = imageHistoryChannelID, channelID == selection,
              canRead(channelID), let current = imageViewerPost else { return }
        let anchor = direction == .older ? imageViewerPosts.first : direction == .newer ? imageViewerPosts.last : current
        guard let anchor else { return }
        let threadID = imageHistoryThreadID, epoch = connectionGeneration, envelope = channels.first { $0.id == channelID }?.channel_key_enc
        let key = UUID();imageHistoryTask?.cancel();imageHistoryRequestID = key
        imageHistoryAdvanceFrom = direction == .around || !advance ? nil : current.id
        imageHistoryLoading = true;imageHistoryError = nil;imageHistoryRetryDirection = direction
        imageHistoryTask = Task { [weak self] in
            guard let self else { return }
            defer { if self.imageHistoryRequestID == key { self.imageHistoryLoading = false;self.imageHistoryTask = nil } }
            do {
                let page = try await api.imageHistory(channelID:channelID,anchorID:anchor.id,threadID:threadID,direction:direction)
                guard !Task.isCancelled,self.connectionGeneration == epoch,self.imageHistoryRequestID == key,
                      self.selection == channelID,self.imageHistoryChannelID == channelID,self.imageHistoryThreadID == threadID,
                      self.channels.first(where:{$0.id == channelID})?.channel_key_enc == envelope,self.canRead(channelID) else { return }
                guard let refreshed = self.refreshedGalleryPage(page.posts) else { return }
                let values = refreshed.filter { !$0.hasDeletedSource(in: self.deletedPostIDs) }
                if direction == .around {
                    if let displayed = self.imageViewerPost, displayed.id != current.id,
                       !values.contains(where: { $0.id == displayed.id }) {
                        // The locally selected image lies outside this page. Its
                        // own centered page supplies the correct adjacent images.
                        self.loadImageHistory(.around)
                        return
                    }
                    self.imageViewerPosts = values
                    if let displayed = self.imageViewerPost,!values.contains(where:{$0.id == displayed.id}) { self.imageViewerPosts = ChatTimeline.merge(values,[displayed]) }
                } else { self.imageViewerPosts = ChatTimeline.merge(self.imageViewerPosts,values) }
                if direction != .newer { self.imageHistoryHasOlder = page.hasOlder }
                if direction != .older { self.imageHistoryHasNewer = page.hasNewer }
                self.imageHistoryHasWindow = true
                self.mergeGalleryArrivals(Array(self.imageHistoryArrivals.values))
                self.imageHistoryArrivals.removeAll()
                if self.imageHistoryAdvanceFrom == current.id,self.imageViewerPost?.id == current.id,let position = self.imageViewerPosition {
                    let index = position - 1 + (direction == .older ? -1 : 1)
                    if self.imageViewerPosts.indices.contains(index) { self.loadViewerImage(self.imageViewerPosts[index]) }
                }
            } catch {
                guard !Task.isCancelled,self.connectionGeneration == epoch,self.imageHistoryRequestID == key else { return }
                self.mergeGalleryArrivals(Array(self.imageHistoryArrivals.values))
                self.imageHistoryArrivals.removeAll()
                guard direction == .around || self.imageViewerPost?.id == anchor.id else { return }
                self.imageHistoryError = "More images could not be loaded. Your current image is still available."
            }
        }
    }

    func retryViewerImage() {
        guard let post = imageViewerPost, imageViewerError != nil, !imageViewerLoading else { return }
        loadViewerImage(post, original: imageViewerRequestedOriginal)
    }
    func viewOriginalImage() {
        if let post = imageViewerPost, !imageViewerLoading, imageViewerQuality != .limitedPreview {
            loadViewerImage(post,original:true)
        }
    }

    @discardableResult func jumpFromImageViewer() -> Bool {
        guard let post = imageViewerPost,(post.channel_id == selection || searchImageOwner != nil),canRead(post.channel_id),!post.hasDeletedSource(in: deletedPostIDs) else {return false}
        guard navigateToMessage(channelID:post.channel_id,postID:post.id,threadID:post.isReply ? post.thread_id : nil) else { return false }
        if imageViewerPost != nil { closeImageViewer() }
        return true
    }

    func closeImageViewer() {
        searchImageOwner = nil;searchImageInCollection = false
        imageViewerUpdates.removeAll()
        galleryDeletedByChannel.removeAll()
        imageLibraryLoader = nil;imageLibraryHasMore = false
        imageHistoryRequestID = nil;imageHistoryTask?.cancel();imageHistoryTask = nil
        imageHistoryAdvanceFrom = nil
        imageHistoryChannelID = nil;imageHistoryThreadID = nil;imageHistoryHasOlder = false;imageHistoryHasNewer = false
        imageHistoryHasWindow = false;imageHistoryArrivals.removeAll()
        imageHistoryLoading = false;imageHistoryError = nil
        imageViewerRequestID = nil
        imageViewerRequestedOriginal = false
        imageViewerTask?.cancel(); imageViewerTask = nil
        imageViewerPost = nil; imageViewerImage = nil;imageViewerFrameCount = 1;imageViewerQuality = .preview
        imageViewerPosts = []; imageViewerLoading = false; imageViewerError = nil
    }

    private func loadViewerImage(_ displayed: ChatPost,original:Bool = false) {
        guard let api = client, let post = attachmentInReader(displayed), canReadImageSource(post),
              let channel = channels.first(where: { $0.id == post.channel_id }) else { closeImageViewer(); return }
        if searchImageOwner != nil, let previous = imageViewerPost, previous.type == "vote", previous.id != post.id {
            imageViewerPosts.removeAll { $0.id == previous.id }
        }
        imageViewerTask?.cancel()
        let requestID = UUID()
        if imageViewerPost.map({ samePreviewAttachment($0, post) }) != true {
            attachmentViewerSelectionID = UUID()
        }
        imageViewerRequestID = requestID
        let fileExtension = (attachmentName(post) as NSString).pathExtension.lowercased()
        let mediaType = post.file_props?.mediaType ?? ""
        let originalRequested = original || ["gif","apng","webp"].contains(fileExtension)
            || ["gif","image/gif","apng","image/apng","webp","image/webp"].contains(mediaType)
        let exceedsTransferLimit = (post.file_props?.size ?? 0) > Int64(NativeViewerImage.maximumBytes + (channel.encrypted ? 40 : 0))
        let loadOriginal = originalRequested && !exceedsTransferLimit
        let keepPreview = originalRequested && imageViewerImage != nil && !imageViewerOriginal
            && imageViewerPost?.id == post.id && imageViewerPost?.channel_id == post.channel_id
        let key = thumbnailIdentity(for: post)?.cacheKey
        let useXL = !originalRequested && !channel.encrypted && !exceedsTransferLimit
        let hit = useXL ? key.flatMap { galleryPreviews.object(forKey: $0) } : nil
        if !keepPreview {
            imageViewerImage = hit ?? cachedThumbnail(for: post)
            imageViewerFrameCount = 1
            imageViewerQuality = .preview
        }
        imageViewerRequestedOriginal = originalRequested
        imageViewerPost = post
        if let index = imageViewerPosts.firstIndex(where: { $0.id == post.id }), post.isNewerRevision(than: imageViewerPosts[index]) {
            updateGallerySource(post)
        }
        imageViewerError = nil
        imageViewerLoading = hit == nil
        updateReadingVisibility(active: false, atBottom: false)
        updateThreadReadingVisibility(active: false, atBottom: false)
        if hit != nil {
            imageViewerTask = nil
            return
        }
        let expected = connectionGeneration
        let expectedEncryption = encryptionGeneration
        imageViewerTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.imageViewerRequestID == requestID { self.imageViewerLoading = false; self.imageViewerTask = nil }
            }
            @MainActor func stillShowsCurrentPhoto() -> Bool {
                guard !Task.isCancelled, self.imageViewerRequestID == requestID,
                      self.connectionGeneration == expected, self.encryptionGeneration == expectedEncryption else { return false }
                guard let displayed = self.imageViewerPost, let current = self.attachmentInReader(displayed),
                      self.canReadImageSource(current),
                      self.channels.first(where: { $0.id == post.channel_id })?.channel_key_enc == channel.channel_key_enc else {
                    self.closeImageViewer()
                    return false
                }
                if current.isNewerRevision(than: displayed) { self.updateGallerySource(current) }
                return true
            }
            @MainActor func readImage(original: Bool) async throws -> NativeViewerImage {
                let data: Data
                if channel.encrypted {
                    guard !exceedsTransferLimit else {
                        throw ChatTransferError(interfaceKey:"This encrypted image exceeds the preview size limit.")
                    }
                    data = try await api.encryptedImageData(postID: post.id, key: self.encryption.key(for: channel))
                } else if original {
                    data = try await api.documentPreviewData(postID: post.id, maximumBytes: NativeViewerImage.maximumBytes)
                } else {
                    data = try await api.thumbnail(postID: post.id, size: .large)
                }
                guard let decoded = try await NativeViewerImage.load(data, original: original) else {
                    throw ChatTransferError(interfaceKey: "Could not display this image within the preview limits. Try again, or save the original file to open it.")
                }
                return decoded
            }
            do {
                var displayingOriginal = loadOriginal
                let decoded: NativeViewerImage
                do {
                    decoded = try await readImage(original: loadOriginal)
                } catch {
                    guard stillShowsCurrentPhoto() else { return }
                    switch error {
                    case is ChatTransferError, ChatAPIError.connection: break
                    // A preview stays while the original is unavailable, but not once access to it was refused.
                    case ChatAPIError.http(401), ChatAPIError.http(403), ChatAPIError.server: throw error
                    default: guard keepPreview else { throw error }
                    }
                    if keepPreview {
                        self.imageViewerError = NativeLocalizedStrings.text("Could not load the original. Showing the preview.")
                        return
                    }
                    guard loadOriginal, !channel.encrypted else { throw error }
                    decoded = try await readImage(original: false)
                    displayingOriginal = false
                }
                guard stillShowsCurrentPhoto() else { return }
                if useXL, let key, decoded.frameCount == 1, !decoded.isFallbackPreview {
                    let size = decoded.image.size
                    let cost = Int(size.width * size.height) * 4
                    if cost <= self.galleryPreviews.totalCostLimit {
                        self.galleryPreviews.setObject(decoded.image, forKey: key, cost: cost)
                    }
                }
                self.imageViewerImage = decoded.image
                self.imageViewerFrameCount = decoded.frameCount
                if exceedsTransferLimit || (displayingOriginal && decoded.isFallbackPreview) {
                    self.imageViewerQuality = .limitedPreview
                } else {
                    self.imageViewerQuality = displayingOriginal ? .original : .preview
                }
                if loadOriginal && !displayingOriginal {
                    self.imageViewerError = NativeLocalizedStrings.text("Could not load the original. Showing the preview.")
                }
            } catch {
                guard stillShowsCurrentPhoto() else { return }
                if let key {
                    self.galleryPreviews.removeObject(forKey: key)
                    if case ChatAPIError.http(let status) = error, status == 401 || status == 403 {
                        self.thumbnailCache.removeObject(forKey: key)
                    }
                }
                self.imageViewerImage = nil
                self.imageViewerFrameCount = 1
                self.imageViewerQuality = loadOriginal ? .original : .preview
                self.imageViewerError = (error as? LocalizedError)?.errorDescription
                    ?? NativeLocalizedStrings.text("Could not load this image. Try again.")
            }
        }
    }

    private func publishDownloadProgress() {
        let fraction = ChatDownloadRecord.totalProgress(activeDownloads.values)
        if aggregateDownloadProgress.value != fraction { aggregateDownloadProgress.send(fraction) }
    }

    private func updateDownload(_ id: UUID, epoch: Int, _ update: (ChatDownloadRecord) -> Void) {
        guard epoch == connectionGeneration, let index = downloadHistory.firstIndex(where: { $0.id == id }) else { return }
        let record = downloadHistory[index], state = record.state
        update(record)
        if record.state != state { downloadStateRevision += 1 }
        if activeDownloads[record.postID] === record { publishDownloadProgress() }
    }
    // A current attachment can still be in Downloads after its message has
    // scrolled out of the timeline. Archive receipts have their own source.
    private func retireCurrentDownloads(where removed: (ChatPost) -> Bool) {
        for record in downloadHistory {
            guard case .current(let post) = downloadSources[record.id], removed(post) else { continue }
            deletedPostIDs.insert(post.id)
            retireDownloadSource(record)
        }
    }

    private func attachmentMatchesRevision(_ post: ChatPost, _ known: ChatPost) -> Bool {
        guard !post.isDeletedPoll, !known.isDeletedPoll else { return false }
        if post.isNewerRevision(than: known) { return true }
        if post.file_props == nil, known.file_props == nil {
            return (known.delete_at ?? 0) == 0 && ChatMessageEditBaseline(post).matchesIdentity(known)
        }
        guard samePreviewAttachment(post, known) else { return false }
        if post.file_props?.is_snippet == true, let previous = post.file_props?.snippet_preview,
           let current = known.file_props?.snippet_preview, !previous.utf8.elementsEqual(current.utf8) { return false }
        return true
    }

    private func matchesReaderAttachment(_ post: ChatPost) -> Bool {
        readerPost(for: post).map { attachmentMatchesRevision(post, $0) } ?? true
    }

    private func retireDownloadSource(_ record: ChatDownloadRecord) {
        record.sourceRemoved = true
        cancelDownload(postID: record.postID, matching: record.id)
    }

    private func reconcileDownloadSource(_ record: ChatDownloadRecord, from source: ChatPost, to fresh: ChatPost) {
        if !attachmentMatchesRevision(source, fresh) {
            retireDownloadSource(record)
        } else if fresh.isNewerRevision(than: source) {
            downloadSources[record.id] = .current(fresh)
        }
    }

    private func reconcileDownloadSources(_ page: ReadableMessageSearchPage) {
        for record in downloadHistory where !record.sourceRemoved {
            guard case .current(let source) = downloadSources[record.id] else { continue }
            if source.hasDeletedSource(in: page.deletedByChannel[source.channel_id] ?? []) {
                retireDownloadSource(record)
                continue
            }
            // An overlapping page can include older versions or omit this post.
            guard let latest = page.latestRevision(of: source) else { continue }
            reconcileDownloadSource(record, from: source, to: latest)
        }
    }

    private func invalidateChangedDownloadSources(_ fresh: ChatPost) {
        for record in downloadHistory where record.postID == fresh.id && record.channelID == fresh.channel_id && !record.sourceRemoved {
            guard case .current(let original) = downloadSources[record.id] else { continue }
            reconcileDownloadSource(record, from: original, to: fresh)
        }
    }

    private func validateDownloadSource(_ post: ChatPost, receiptID: UUID? = nil) -> Bool {
        guard canSaveAttachment(post) else { return false }
        var source = post
        if let receiptID {
            guard downloadHistory.first(where: { $0.id == receiptID })?.sourceRemoved == false,
                  case .current(let latest) = downloadSources[receiptID] else { return false }
            source = latest
        }
        if let known = readerPost(for: source), !attachmentMatchesRevision(source, known) {
            invalidateChangedDownloadSources(known)
            return false
        }
        return true
    }

    func canSaveAttachment(_ post: ChatPost) -> Bool {
        canRead(post.channel_id) && !pollContentWasRemoved(post) && !post.hasDeletedSource(in: deletedPostIDs)
    }

    private func canReserveDownload(postID: Int64) -> Bool {
        downloading.isEmpty || (!downloading.contains(postID) && !downloadHistory.contains { $0.state == .choosing })
    }

    func canStartSavingAttachment(_ post: ChatPost) -> Bool {
        canSaveAttachment(post) && canReserveDownload(postID: post.id)
    }

    private func reserveDownload(post: ChatPost, filename: String, encrypted: Bool, source: AttachmentSource) -> UUID? {
        guard canReserveDownload(postID: post.id) else { return nil }
        let record = ChatDownloadRecord(id: UUID(), postID: post.id, channelID: post.channel_id, filename: filename, encrypted: encrypted, startedAt: Date())
        downloading.insert(post.id)
        activeDownloads[post.id] = record
        downloadSources[record.id] = source
        downloadHistory.insert(record, at: 0)
        return record.id
    }
    private func releaseDownload(postID: Int64, id: UUID, epoch: Int) {
        guard epoch == connectionGeneration, activeDownloads[postID]?.id == id else { return }
        downloading.remove(postID); activeDownloads.removeValue(forKey: postID); publishDownloadProgress(); downloadTasks.removeValue(forKey: postID); downloadPanels.removeValue(forKey: postID)
    }
    private func commitDownload(_ id: UUID, epoch: Int, destination: URL, commit: (URL) throws -> Void) throws {
        let previousPath = ChatSavedDownloadFile.canonicalPath(at: destination)
        try commit(destination)
        let savedPath = ChatSavedDownloadFile.canonicalPath(at: destination)
        for prior in downloadHistory where prior.state == .saved {
            guard prior.savedPath == previousPath || prior.savedPath == savedPath
                    || prior.destination?.standardizedFileURL == destination.standardizedFileURL else { continue }
            updateDownload(prior.id, epoch: epoch) { $0.available = false; $0.state = .replaced }
        }
        updateDownload(id, epoch: epoch) { record in
            if record.destination != destination { record.filename = ChatMultipartBody.safeFilename(destination.lastPathComponent) }
            record.destination = destination
            record.savedPath = savedPath
            record.fileBytes = ((try? FileManager.default.attributesOfItem(atPath: destination.path)[.size]) as? NSNumber)?.int64Value
            record.available = true
            record.failure = nil
            record.state = .saved
        }
    }
    /// Another file can take the name during a long transfer. It stays, and this download gets a free name beside it.
    private func commitDownload(_ id: UUID, epoch: Int, to destination: URL, replacing: Bool, check: () throws -> Void, commit: (URL) throws -> Void) async throws {
        var place = destination
        while true {
            try Task.checkCancellation()
            try check()
            guard downloadHistory.first(where: { $0.id == id })?.state.active == true else { throw CancellationError() }
            do { return try commitDownload(id, epoch: epoch, destination: place, commit: commit) }
            catch let error as CocoaError where !replacing && error.code == .fileWriteFileExists {
                let pending = downloadHistory.filter { $0.id != id && $0.state.active }.compactMap(\.destination)
                place = await ChatSavedDownloadFile.suggestedDestination(filename: destination.lastPathComponent,
                                                                         preferredFolder: destination.deletingLastPathComponent(), pending: pending)
            }
        }
    }
    private func downloadProgress(_ id: UUID, epoch: Int) -> ChatDownloadProgressRelay {
        ChatDownloadProgressRelay { [weak self] received, expected in
            Task { @MainActor in self?.updateDownload(id, epoch: epoch) { $0.progress(received: received, expected: expected) } }
        }
    }
    private func finishDownloadFailure(_ error: Error, id: UUID, epoch: Int) {
        let cancelled = error is CancellationError || (error as? URLError)?.code == .cancelled
        let message = (error as? ChatTransferError)?.errorDescription ?? (error as? ChatCryptoError)?.errorDescription ?? (error as? ChatAPIError)?.errorDescription ?? NativeLocalizedStrings.text("Could not save this attachment. Check the connection or choose another location.")
        updateDownload(id, epoch: epoch) { record in if record.state.active { record.state = cancelled ? .cancelled : .failed; record.failure = cancelled ? nil : message } }
        if !cancelled, epoch == connectionGeneration { self.error = message }
    }
    func cancelDownload(postID: Int64, matching expectedID: UUID? = nil) {
        if let expectedID, activeDownloads[postID]?.id != expectedID { return }
        if let record = activeDownloads[postID] {
            guard record.state.active else { return }
            updateDownload(record.id, epoch: connectionGeneration) { $0.state = .cancelled }
        }
        downloadTasks[postID]?.task.cancel(); downloadPanels[postID]?.cancel(nil)
    }
    /// Nobody chose a place for this file, so say where it went.
    func noteSavedDownload(_ id: UUID, at destination: URL) {
        let folder = destination.deletingLastPathComponent().lastPathComponent
        showNotice(.init(kind: .saved, text: NativeLocalizedStrings.objects("Saved “%@” to %@.", destination.lastPathComponent, folder), downloadID: id))
    }
    func suggestedDownloadDestination(filename: String) async -> URL {
        let pending = downloadHistory.filter { $0.state.active }.compactMap(\.destination)
        return await ChatSavedDownloadFile.suggestedDestination(filename: filename, preferredFolder: downloadPreferences.initialFolder, pending: pending)
    }

    private func chooseDownloadDestination(filename: String, postID: Int64, receiptID: UUID, asks: Bool = false,
                                           choose: ((String) async -> URL?)?) async -> (url: URL, chosen: Bool)? {
        let proposed = await suggestedDownloadDestination(filename: filename)
        guard !Task.isCancelled, activeDownloads[postID]?.id == receiptID,
              downloadHistory.first(where: { $0.id == receiptID })?.state == .choosing else { return nil }
        if let choose { return await choose(proposed.lastPathComponent).map { ($0, true) } }
        guard asks || downloadPreferences.asksWhereToSave else { return (proposed, false) }
        let panel = NSSavePanel()
        panel.title = "Save attachment"
        panel.directoryURL = proposed.deletingLastPathComponent()
        panel.nameFieldStringValue = proposed.lastPathComponent
        downloadPanels[postID] = panel
        let accepted = await withCheckedContinuation { continuation in panel.begin { continuation.resume(returning: $0 == .OK) } }
        if downloadPanels[postID] === panel { downloadPanels.removeValue(forKey: postID) }
        return accepted ? panel.url.map { ($0, true) } : nil
    }
    func saveAttachment(_ post: ChatPost, chooseDestination: ((String) async -> URL?)? = nil, asks: Bool = false,
                        openAfterSaving: ((URL) -> Bool)? = nil,
                        confirmOpening: ((ChatSavedFileOpening.Review) async -> ChatSavedFileOpening.Decision)? = nil,
                        revealer: ((URL) -> Void)? = nil) async {
        guard let api = client, validateDownloadSource(post), let channel = channels.first(where: { $0.id == post.channel_id }) else { return }
        let epoch = connectionGeneration, keyEpoch = encryptionGeneration
        let filename = ChatMultipartBody.safeFilename(attachmentName(post))
        guard let id = reserveDownload(post: post, filename: filename, encrypted: channel.encrypted, source: .current(post)) else { return }
        defer { releaseDownload(postID: post.id, id: id, epoch: epoch) }
        let place = await chooseDownloadDestination(filename: filename, postID: post.id, receiptID: id, asks: asks, choose: chooseDestination)
        guard let (destination, chosen) = place, ChatSavedDownloadFile.validDestination(destination), !Task.isCancelled, epoch == connectionGeneration, client === api,
              downloadHistory.first(where: { $0.id == id })?.state == .choosing,
              !channel.encrypted || encryptionGeneration == keyEpoch, validateDownloadSource(post, receiptID: id),
              let current = channels.first(where: { $0.id == post.channel_id }), current.encrypted == channel.encrypted, current.channel_key_enc == channel.channel_key_enc else {
            updateDownload(id, epoch: epoch) { if $0.state.active { $0.state = .cancelled } }; return
        }
        // The usual place can be missing for a while, for example on a disk that is not connected. That is not a new choice.
        // Neither is another place for this one file after a failure.
        if chooseDestination != nil || downloadPreferences.asksWhereToSave { downloadPreferences.remember(destination: destination) }
        let key: Data?
        do { key = current.encrypted ? try encryption.key(for: current) : nil }
        catch { finishDownloadFailure(error, id: id, epoch: epoch); return }
        updateDownload(id, epoch: epoch) { $0.beginTransfer(to: destination, size: post.file_props?.size) }
        let progress = downloadProgress(id, epoch: epoch)
        let transfer = Task {
            try await api.saveAttachment(postID: post.id, to: destination, replacing: chosen, decryptionKey: key, onProgress: { progress.update(received: $0, expected: $1) }, authorizeCommit: { commit in
                try Task.checkCancellation()
                @MainActor func check() throws { guard self.connectionGeneration == epoch, self.client === api, self.validateDownloadSource(post, receiptID: id),
                      !channel.encrypted || self.encryptionGeneration == keyEpoch,
                      let fresh = self.channels.first(where: { $0.id == post.channel_id }), fresh.encrypted == channel.encrypted, fresh.channel_key_enc == channel.channel_key_enc,
                      self.downloadHistory.first(where: { $0.id == id })?.state.active == true else { throw CancellationError() } }
                try check()
                self.updateDownload(id, epoch: epoch) { let bytes = progress.snapshot(); $0.progress(received: bytes.received, expected: bytes.expected); $0.state = .verifying }
                try await self.commitDownload(id, epoch: epoch, to: destination, replacing: chosen, check: check, commit: commit)
            })
        }
        downloadTasks[post.id] = (key != nil, transfer)
        do {
            try await withTaskCancellationHandler { try await transfer.value } onCancel: { transfer.cancel() }
            guard !Task.isCancelled, epoch == connectionGeneration, client === api, canSaveAttachment(post),
                  !channel.encrypted || encryptionGeneration == keyEpoch,
                  channels.first(where: { $0.id == post.channel_id })?.channel_key_enc == channel.channel_key_enc else { return }
            if let openAfterSaving {
                // Saving is finished before a user reviews opening the result.
                releaseDownload(postID: post.id, id: id, epoch: epoch)
                await openDownload(id, opener: openAfterSaving, confirmOpening: confirmOpening, revealer: revealer) { [weak self] in
                    // The file is there, although it was not opened.
                    self?.noteSavedDownload(id, at: self?.downloadHistory.first { $0.id == id }?.destination ?? destination)
                }
            } else if chooseDestination == nil, !downloadPreferences.asksWhereToSave {
                noteSavedDownload(id, at: downloadHistory.first { $0.id == id }?.destination ?? destination)
            }
        } catch { finishDownloadFailure(error, id: id, epoch: epoch) }
    }
    func originalImageData(_ post: ChatPost) async throws -> Data {
        guard let api = client, let channel = channels.first(where: { $0.id == post.channel_id }) else { throw ChatAPIError.connection }
        return channel.encrypted ? try await api.encryptedImageData(postID: post.id, key: encryption.key(for: channel))
            : try await api.documentPreviewData(postID: post.id, maximumBytes: NativeViewerImage.maximumBytes)
    }
    func writeDraggedFile(_ post: ChatPost, to file: URL) async throws {
        guard let api = client, canSaveAttachment(post), let channel = channels.first(where: { $0.id == post.channel_id }) else { throw CancellationError() }
        let epoch = connectionGeneration, keyEpoch = encryptionGeneration
        // Whoever takes the file may have made room for it with an empty one. Nothing that appears later is replaced.
        let replacing = FileManager.default.fileExists(atPath: file.path)
        // Shown in Downloads and on the message, where it can be stopped. A second copy of the same file goes without.
        let id = reserveDownload(post: post, filename: ChatMultipartBody.safeFilename(attachmentName(post)), encrypted: channel.encrypted, source: .current(post))
        defer { if let id { releaseDownload(postID: post.id, id: id, epoch: epoch) } }
        do {
            let key = channel.encrypted ? try encryption.key(for: channel) : nil
            if let id { updateDownload(id, epoch: epoch) { $0.beginTransfer(to: file, size: post.file_props?.size) } }
            let progress = id.map { downloadProgress($0, epoch: epoch) }
            let transfer = Task {
                try await api.saveAttachment(postID: post.id, to: file, replacing: replacing, decryptionKey: key, onProgress: { progress?.update(received: $0, expected: $1) }, authorizeCommit: { commit in
                    try Task.checkCancellation()
                    guard self.connectionGeneration == epoch, self.canSaveAttachment(post), key == nil || self.encryptionGeneration == keyEpoch else { throw CancellationError() }
                    guard let id else { return try commit(file) }
                    guard self.downloadHistory.first(where: { $0.id == id })?.state.active == true else { throw CancellationError() }
                    try self.commitDownload(id, epoch: epoch, destination: file, commit: commit)
                })
            }
            if id != nil { downloadTasks[post.id] = (key != nil, transfer) }
            try await withTaskCancellationHandler { try await transfer.value } onCancel: { transfer.cancel() }
        } catch {
            if let id { finishDownloadFailure(error, id: id, epoch: epoch); throw error }
            if epoch == connectionGeneration, !(error is CancellationError) {
                self.error = (error as? LocalizedError)?.errorDescription ?? NativeLocalizedStrings.text("Could not save this attachment. Check the connection or choose another location.")
            }
            throw error
        }
    }
    private func canReadDownload(_ record:ChatDownloadRecord) -> Bool {
        guard record.encrypted else { return true }
        if case .archive(_,_,let archive,_) = downloadSources[record.id] { return canReadArchive(archive) }
        return channels.first(where: { $0.id == record.channelID })?.encrypted == true && canRead(record.channelID)
    }
    private func downloadEnvelope(_ record:ChatDownloadRecord) -> String? {
        if case .archive(_,_,let archive,_) = downloadSources[record.id] { return archive.props.channel.channel_key_enc }
        return channels.first(where:{$0.id == record.channelID})?.channel_key_enc
    }
    func downloadIsLocked(_ record: ChatDownloadRecord) -> Bool { record.encrypted && !canReadDownload(record) }
    func downloadName(_ record: ChatDownloadRecord) -> String { downloadIsLocked(record) ? "Encrypted attachment" : record.filename }
    func canUseSavedDownload(_ record: ChatDownloadRecord) -> Bool { record.state == .saved && record.available && canReadDownload(record) }
    func refreshDownloadFiles() async {
        guard !checkingDownloadFiles else { return }; checkingDownloadFiles = true; let epoch = connectionGeneration
        defer { if epoch == connectionGeneration { checkingDownloadFiles = false } }
        let files = downloadHistory.filter { $0.state == .saved }.compactMap { record in record.destination.map { (record.id, $0) } }
        let results = await Task.detached { files.map { ($0.0, ChatSavedDownloadFile.available($0.1)) } }.value
        guard epoch == connectionGeneration, !Task.isCancelled else { return }
        for (id, exists) in results { updateDownload(id, epoch: epoch) { if $0.state == .saved { $0.available = exists } } }
    }
    private func cancelPendingSavedFileOpen() {
        savedFileOpening.retire(); savedFileOpenPrompt.cancel(); savedFileOpenContext = nil
    }
    func openSavedAttachment(at url: URL, postID: Int64, expectedAccount: Int,
                             opener: ((URL) -> Bool)? = nil,
                             confirmOpening: ((ChatSavedFileOpening.Review) async -> ChatSavedFileOpening.Decision)? = nil,
                             revealer: ((URL) -> Void)? = nil, declined: (() -> Void)? = nil) async {
        guard expectedAccount == connectionGeneration,
              let record = downloadHistory.first(where: { $0.postID == postID && $0.state == .saved && $0.destination?.standardizedFileURL == url.standardizedFileURL }) else { return }
        await openDownload(record.id, opener: opener, confirmOpening: confirmOpening, revealer: revealer, declined: declined)
    }
    func openDownload(_ id: UUID, reveal: Bool = false, opener: ((URL) -> Bool)? = nil,
                      confirmOpening: ((ChatSavedFileOpening.Review) async -> ChatSavedFileOpening.Decision)? = nil,
                      revealer: ((URL) -> Void)? = nil, declined: (() -> Void)? = nil) async {
        guard let record = downloadHistory.first(where: { $0.id == id }), record.state == .saved,
              canReadDownload(record), let url = record.destination else { return }
        // Another file is waiting for its answer. This one is saved, and nobody was asked about it.
        guard reveal || (savedFileOpenContext == nil && !savedFileOpening.busy) else { declined?(); return }
        let epoch = connectionGeneration, keyEpoch = encryptionGeneration
        let envelope = downloadEnvelope(record)
        let intent: UUID?
        if reveal { intent = nil }
        else {
            let next = UUID(); intent = next
            savedFileOpenContext = .init(id: next, record: record, keyEnvelope: envelope)
        }
        defer { if let intent, savedFileOpenContext?.id == intent { savedFileOpenContext = nil } }
        func checkCurrent() throws {
            try Task.checkCancellation()
            guard epoch == connectionGeneration, keyEpoch == encryptionGeneration,
                  intent == nil || savedFileOpenContext?.id == intent,
                  downloadHistory.first(where: { $0.id == id }) === record,
                  record.state == .saved, record.destination?.standardizedFileURL == url.standardizedFileURL,
                  canReadDownload(record) && downloadEnvelope(record) == envelope else { throw CancellationError() }
        }
        let available = await Task.detached { ChatSavedDownloadFile.available(url) }.value
        do { try checkCurrent() } catch { return }
        updateDownload(id, epoch: epoch) { $0.available = available }
        guard available else {
            if declined != nil { self.error = ChatSavedFileOpeningError.unavailable.errorDescription }
            return
        }
        let revealFile: (URL) -> Void = revealer ?? { NSWorkspace.shared.activateFileViewerSelecting([$0]) }
        do {
            let result: ChatSavedFileOpening.Result
            if reveal {
                result = try await savedFileOpening.reveal(url: url, checkCurrent: checkCurrent, reveal: revealFile)
            } else {
                result = try await savedFileOpening.request(url: url, checkCurrent: checkCurrent,
                    confirm: confirmOpening ?? { [self] in await savedFileOpenPrompt.confirm($0) },
                    open: opener ?? { NSWorkspace.shared.open($0) }, reveal: revealFile)
            }
            if result == .opened { updateDownload(id, epoch: epoch) { $0.failure = nil } }
            if result == .cancelled || result == .busy { declined?() }
        } catch is CancellationError { }
        catch {
            guard (try? checkCurrent()) != nil else { return }
            updateDownload(id, epoch: epoch) {
                if error as? ChatSavedFileOpeningError == .unavailable { $0.available = false }
                $0.failure = error.localizedDescription
            }
            // Save & open was asked from the message, where the Downloads row is not in view.
            if declined != nil { self.error = error.localizedDescription }
        }
    }
    func canRetryDownload(_ record: ChatDownloadRecord) -> Bool {
        guard !record.state.active, canReserveDownload(postID: record.postID), downloadSources[record.id] != nil else { return false }
        switch downloadSources[record.id] {
        case .current(let post): return !record.sourceRemoved && canSaveAttachment(post) && matchesReaderAttachment(post)
        case .archive(_,_,let archive,_): return canReadArchive(archive)
        case nil: return false
        }
    }
    func retryDownload(_ id: UUID, chooseDestination: ((String) async -> URL?)? = nil) async {
        guard let record = downloadHistory.first(where: { $0.id == id }), canRetryDownload(record), let source = downloadSources[id] else { return }
        let epoch = connectionGeneration
        // The same place would fail in the same way, and another copy can be meant for another place.
        let asks = record.state != .cancelled
        switch source {
        case .current(let post): await saveAttachment(post, chooseDestination: chooseDestination, asks: asks)
        case .archive(let kind, let name, let archive, let post):
            let keyEpoch = encryptionGeneration
            guard let api = client, let next = reserveDownload(post: post, filename: record.filename, encrypted: archive.props.channel.encrypted, source: source) else { return }
            defer { releaseDownload(postID: post.id, id: next, epoch: epoch) }
            let place = await chooseDownloadDestination(filename: record.filename, postID: post.id, receiptID: next, asks: asks, choose: chooseDestination)
            guard let (destination, chosen) = place, ChatSavedDownloadFile.validDestination(destination), !Task.isCancelled, epoch == connectionGeneration,
                  !archive.props.channel.encrypted || keyEpoch == encryptionGeneration,canReadArchive(archive),
                  downloadHistory.first(where: { $0.id == next })?.state == .choosing else { updateDownload(next, epoch: epoch) { if $0.state.active { $0.state = .cancelled } }; return }
            if chooseDestination != nil || downloadPreferences.asksWhereToSave { downloadPreferences.remember(destination: destination) }
            do { try await transferArchivedAttachment(kind: kind, name: name, archive: archive, post: post, to: destination, chosen: chosen, expected: epoch, id: next, api: api) }
            catch { finishDownloadFailure(error, id: next, epoch: epoch) }
        }
    }
    func clearDownloadHistory(cancelActive: Bool = false) {
        cancelPendingSavedFileOpen()
        if cancelActive { for post in Array(downloading) { cancelDownload(postID: post) } }
        let removed = downloadHistory.filter { !$0.state.active }.map(\.id)
        downloadHistory.removeAll { removed.contains($0.id) }; for id in removed { downloadSources.removeValue(forKey: id) }
    }

    func stickerName(_ post: ChatPost) -> String? {
        guard canRead(post.channel_id) else { return nil }
        let text = messageText(post).trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.hasPrefix(":"), text.hasSuffix(":"), text.count > 2 else { return nil }
        let name = String(text.dropFirst().dropLast())
        return ChatSticker.validName(name) ? name : nil
    }

    struct StickerDestination: Hashable, Identifiable {
        let account: Int
        let channelID: Int64
        let threadID: Int64?
        var id: Self { self }
    }

    func stickerDestination(inThread: Bool) -> StickerDestination? {
        guard let channelID = selection, canRead(channelID), canInteract, selectedConversationIsWritable, !sending, !isEditingMessage else { return nil }
        if inThread {
            guard canComposeInThread, let root = threadRoot else { return nil }
            return StickerDestination(account: accountGeneration, channelID: channelID, threadID: root.id)
        }
        return StickerDestination(account: accountGeneration, channelID: channelID, threadID: nil)
    }

    func sendSticker(_ name: String, to destination: StickerDestination) async {
        let inThread = destination.threadID != nil
        guard !preparingComposerAttachment else { error = NativeLocalizedStrings.text("Wait for the attachment to finish preparing."); return }
        if destination.account == accountGeneration, destination.channelID == selection, connected, liveStatus != .live {
            error = NativeLocalizedStrings.text("The sticker was not sent. Wait until Chat is connected again."); return
        }
        guard attachmentBatch == nil, stickerDestination(inThread: inThread) == destination,
              stickers.contains(name), let channel = selectedChannel, let api = client, let connectionID = live?.connectionID else { return }
        let threadID = destination.threadID ?? 0
        let expected = destination.account
        let reader = historyViewportToken
        let place = NativeDeliveryChecks.Place(channelID: channel.id, rootID: threadID > 0 ? threadID : nil)
        sending = true; error = nil
        defer { if expected == connectionGeneration { sending = false } }
        var dispatched = false
        do {
            let wire = try wireMessage(":" + name + ":", channelID: channel.id)
            let post = try await Self.dispatching(&dispatched) { try await api.sendSticker(channelID: channel.id, name: name, wireText: wire, connectionID: connectionID, threadID: threadID) }
            guard expected == connectionGeneration else { return }
            if selection == channel.id {
                applyCanonical(post)
                if inThread { returnToLatestAfterReply(in: threadID) } else { returnToLatestAfterSend(from: reader) }
            }
            settleNotice(about: .sticker(place, name))
            if threadID > 0 { refreshThreadHeader(channelID: channel.id, rootID: threadID) }
        } catch {
            guard expected == connectionGeneration else { return }
            let reason = (error as? LocalizedError)?.errorDescription ?? NativeLocalizedStrings.text("The sticker was not sent. Try again.")
            if dispatched { ChatLog.unconfirmed(error) }
            if !dispatched, selection == channel.id, (error as? ChatAPIError)?.isDefiniteRefusal != false { self.error = reason; return }
            // A sticker leaves no draft, so this stays until it is dismissed, also after a reconnect or in another conversation.
            showNotice(.init(kind: .delivery, text: dispatched
                ? NativeLocalizedStrings.object("A sticker in %@ could not be confirmed. Check the recent messages before sending it again.", title(channel))
                : NativeLocalizedStrings.objects("A sticker was not sent to %@. %@", title(channel), reason), leadsToChannelID: channel.id, about: dispatched ? nil : .sticker(place, name)))
        }
    }

    func send() async {
        guard canSend else { return }
        if startsCommand(draft), let channelID = selection {
            let epoch = accountGeneration
            do { if try await submitSlashCommand(inThread: false) { return } }
            catch is CancellationError { reportUncheckedText(channelID: channelID, rootID: nil, epoch: epoch); return }
            catch { if selection == channelID { self.error = error.localizedDescription } else { reportUncheckedText(channelID: channelID, rootID: nil, epoch: epoch) }; return }
            guard canSend, selection == channelID else { reportUncheckedText(channelID: channelID, rootID: nil, epoch: epoch); return }
        }
        guard canSend, let delivery = takeComposerText(inThread: false) else { return }
        await deliverPendingMessages(delivery)
    }

    /// The check whether the text names a command ended without sending it, for example because another conversation was opened.
    private func reportUncheckedText(channelID: Int64, rootID: Int64?, epoch: Int) {
        guard epoch == accountGeneration, connected, (rootID.map { threadDrafts[$0] } ?? drafts[channelID])?.isEmpty == false else { return }
        reportOutcome(NativeLocalizedStrings.text(rootID == nil ? "Your message was not sent. Your draft is kept." : "Your reply was not sent. It is kept as a draft."), in: channelID, about: .text(.init(channelID: channelID, rootID: rootID)))
    }

    /// Return and Send use this. Ordinary text leaves the composer before this returns,
    /// so the next key already belongs to the next message.
    func submitMessage(inThread: Bool = false) {
        guard inThread ? canReply && slashAllowsSubmission(replyDraft) && slashCommandRequest == nil : canSend else {
            // The running command may be in another conversation, where its progress is shown.
            if submittedSlashCommand != nil, canInteract, startsCommand(inThread ? replyDraft : draft) {
                error = NativeLocalizedStrings.text("Another command is still running. Send this when it has finished.")
            }
            return
        }
        if let command = takeSlashCommand(inThread: inThread) {
            Task { await runSubmittedSlashCommand(command) }
        } else if startsCommand(inThread ? replyDraft : draft) {
            Task { if inThread { await sendReply() } else { await send() } }
        } else if let delivery = takeComposerText(inThread: inThread) {
            Task { await deliverPendingMessages(delivery) }
        }
    }

    /// Returns the delivery to start. A message added to a running delivery returns nil.
    private func takeComposerText(inThread: Bool) -> Int? {
        guard client != nil, live?.connectionID != nil,
              let channelID = inThread ? threadRoot?.channel_id : selection else { return nil }
        let rootID = inThread ? threadRoot?.id : nil, text = inThread ? replyDraft : draft
        guard !deliveryChecks.asksBeforeSending(text, at: .init(channelID: channelID, rootID: rootID)) else {
            error = NativeLocalizedStrings.text("The start of this text may already have been sent. Check the conversation. Send again to send all of it.")
            return nil
        }
        let starts = !deliveringText
        pendingMessages.append(.init(channelID: channelID, rootID: rootID, text: text,
                                     encrypted: channels.first(where: { $0.id == channelID })?.encrypted != false, reader: historyViewportToken,
                                     earlier: deliveryChecks.attempts[.init(channelID: channelID, rootID: rootID)],
                                     settles: Set(textNotices(at: .init(channelID: channelID, rootID: rootID)).map(\.id))))
        if inThread { replyDraft = "" } else { draft = "" }
        guard starts else { return nil }
        sending = true
        textDelivery = connectionGeneration
        error = nil
        return connectionGeneration
    }

    /// One request at a time, in the order written. The first failure returns every waiting message to its composer.
    @discardableResult
    private func deliverPendingMessages(_ delivery: Int) async -> Bool {
        var delivered = true
        while delivered, delivery == connectionGeneration, let message = pendingMessages.first {
            delivered = await deliver(message, delivery)
        }
        if delivery == connectionGeneration { sending = false; textDelivery = nil }
        return delivered
    }

    /// A reply written in a notification. It waits for the connection, for example when macOS opened the app for it.
    func replyFromNotification(_ destination: ChatNotificationDestination, text: String, at date: Date = Date()) {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let id = UUID()
        notificationReplies.append((id, destination, text, date))
        sendNotificationReplies()
        if notificationReplies.contains(where: { $0.id == id }) { keepReplyVisible(id) }
    }
    /// A short interruption is worth waiting for. After that the text belongs where it can be seen and is saved.
    private func keepReplyVisible(_ id: UUID) {
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: Self.notificationReplyWait)
            self?.keepUnsentNotificationReplies(id)
        }
    }
    static var notificationReplyWait: UInt64 = 20_000_000_000
    /// Without an ID, all of them.
    func keepUnsentNotificationReplies(_ id: UUID? = nil) {
        guard connected, liveStatus != .live else { return }
        let waiting = notificationReplies.filter { $0.destination.accountScope == notificationRouting.activeScope && (id == nil || $0.id == id) }
        notificationReplies.removeAll { reply in waiting.contains { $0.id == reply.id } }
        for reply in waiting {
            keepAsDraft(pendingMessage(reply.destination, text: reply.text))
            reportUnsentReply(reply.destination, reason: Self.replyKeptNotice, opening: false)
        }
    }
    private static var replyKeptNotice: String { NativeLocalizedStrings.text("Your reply was not sent. It is kept as a draft.") }
    private func pendingMessage(_ destination: ChatNotificationDestination, text: String) -> PendingMessage {
        PendingMessage(channelID: destination.channelID, rootID: destination.threadID, text: text,
                       encrypted: channelsByID[destination.channelID]?.encrypted ?? destination.encrypted, reader: historyViewportToken,
                       notification: destination)
    }
    /// Quitting must not lose a reply that still waits for the connection, even before signing in.
    private func storeNotificationReplies() {
        func isOpen(_ destination: ChatNotificationDestination) -> Bool { connected && destination.accountScope == notificationRouting.activeScope }
        for reply in notificationReplies where isOpen(reply.destination) { keepAsDraft(pendingMessage(reply.destination, text: reply.text)) }
        // This replaces the whole file, so the others are added afterwards.
        flushRecoverableDrafts()
        for reply in notificationReplies where !isOpen(reply.destination) && !reply.destination.encrypted {
            let destination = reply.destination
            try? draftStore?.add(.init(channelID: destination.channelID, rootID: destination.threadID, text: reply.text), scope: destination.accountScope)
        }
        notificationReplies = []
    }
    /// The notice stays while conversations change. `error` would be cleared by the next history load.
    private func reportUnsentReply(_ destination: ChatNotificationDestination, reason: String, opening: Bool) {
        let name = channels.first { $0.id == destination.channelID }.map { title($0) }
        showNotice(.init(kind: .conversation, text: name.map { NativeLocalizedStrings.objects("%@: %@", $0, reason) } ?? reason, reply: destination))
        // Somebody working in this window keeps their place, and opens the reply from the notice.
        if opening, liveStatus == .live, !windowIsActive { receiveNotification(destination) }
    }
    private static var messageKeptNotice: String { NativeLocalizedStrings.text("Your message was not sent. Your draft is kept.") }
    /// `error` appears in the open conversation and goes when another one opens. The reason belongs where the message was written.
    private func nameConversation(of message: PendingMessage) {
        guard message.channelID != selection, message.notification == nil, let reason = error else { return }
        reportUnsentText(message, reason: reason)
        error = nil
    }
    private func reportUnsentText(_ message: PendingMessage, reason: String) {
        let name = channelsByID[message.channelID].map(title) ?? titlesOfUnsentText[message.channelID]
        showNotice(.init(kind: .delivery, text: name.map { NativeLocalizedStrings.objects("%@: %@", $0, reason) } ?? reason, leadsToChannelID: message.channelID, about: .text(message.place)))
    }
    /// Messages that waited behind the failed one were not even tried. They are in their composers again, wherever that is.
    private func reportUntriedMessages(_ returned: [PendingMessage], failed: PendingMessage) {
        var told: Set<NativeDeliveryChecks.Place> = failed.notification == nil ? [failed.place] : []
        for message in returned where message.id != failed.id && message.notification == nil && told.insert(message.place).inserted {
            if message.channelID == selection, error == nil { error = Self.messageKeptNotice }
            else { reportUnsentText(message, reason: message.rootID == nil ? Self.messageKeptNotice : Self.replyKeptNotice) }
        }
    }
    private func reportUnsentReplies(_ returned: [PendingMessage], failed: UUID) {
        for message in returned {
            guard let destination = message.notification else { continue }
            if message.id == failed, let reason = error {
                error = nil
                reportUnsentReply(destination, reason: reason, opening: true)
            } else { reportUnsentReply(destination, reason: Self.replyKeptNotice, opening: false) }
        }
    }

    private func sendNotificationReplies(now: Date = Date()) {
        guard connected, liveStatus == .live, live?.connectionID != nil, !notificationReplies.isEmpty else { return }
        let waiting = notificationReplies.filter { $0.destination.accountScope == notificationRouting.activeScope }
        notificationReplies.removeAll { $0.destination.accountScope == notificationRouting.activeScope }
        for (_, destination, text, date) in waiting {
            let message = pendingMessage(destination, text: text)
            // Nobody expects a reply to leave long after it was written, and a command needs its review.
            guard now.timeIntervalSince(date) < 120, canDeliver(message), !sending || deliveringText, !startsCommand(text),
                  !deliveryChecks.asksBeforeSending(text, at: message.place) else {
                keepAsDraft(message)
                // Long after it was written, nothing opens by itself.
                reportUnsentReply(destination, reason: Self.replyKeptNotice, opening: now.timeIntervalSince(date) < 20)
                continue
            }
            // Saved drafts of a thread need its conversation, also when that thread was never opened.
            if let rootID = message.rootID { threadDraftChannelIDs[rootID] = message.channelID }
            pendingMessages.append(message)
            guard !deliveringText else { continue }
            sending = true; textDelivery = connectionGeneration; error = nil
            let delivery = connectionGeneration
            Task { await deliverPendingMessages(delivery) }
        }
    }

    /// After a reply nobody asked for this, so a failure needs no word. The conversation simply stays unread.
    func markNotificationRead(_ destination: ChatNotificationDestination, afterReply: Bool = false) async {
        // macOS can open the app for this, or the connection can be down. It is done once connected.
        guard connected, liveStatus == .live, let api = client, let connectionID = live?.connectionID else { notificationReads.append(destination); return }
        guard notificationRouting.activeScope == destination.accountScope else { return }
        let expected = connectionGeneration, channelID = destination.channelID
        do {
            // The person saw the notified message, and knows their own replies directly after it. Nothing else counts as read.
            if let rootID = destination.threadID {
                let later = try await api.threadWindow(channelID: channelID, rootID: rootID, postID: destination.postID, previous: 0, next: 30)
                    .filter { $0.id > destination.postID }
                try checkConversationSession(expected)
                // The server can only mark a whole thread.
                if later.count < 30, later.allSatisfy({ $0.creator_id == currentUserID || ($0.delete_at ?? 0) > 0 }) {
                    try await api.viewThread(channelID: channelID, rootID: rootID)
                }
            } else {
                let page = try await api.newerPosts(channelID: channelID, after: destination.postID).sorted { $0.id < $1.id }
                try checkConversationSession(expected)
                let own = page.filter { $0.id > destination.postID }.prefix { $0.creator_id == currentUserID }
                let through = (page.filter { $0.id == destination.postID } + own).map(\.create_at).max() ?? destination.postTime
                if through.isFinite, through < Double(Int64.max), through > channels.first(where: { $0.id == channelID })?.last_view_at ?? 0 {
                    try await api.viewChannel(channelID, through: Int64(through), connectionID: connectionID)
                }
            }
            try checkConversationSession(expected)
        } catch {
            guard expected == connectionGeneration, !(error is CancellationError) else { return }
            if !afterReply { self.error = NativeLocalizedStrings.text("Could not mark everything as read. Try again.") }
        }
        refreshChannels()
    }

    private func canDeliver(_ message: PendingMessage) -> Bool {
        connected && liveStatus == .live && canRead(message.channelID) && pendingChannelClosures[message.channelID] == nil
            && channels.first(where: { $0.id == message.channelID }).map { readOnlyConversation($0) == nil } == true
            && message.rootID.map(deletedPostIDs.contains) != true
    }

    private func finishDelivery(of message: PendingMessage, as post: ChatPost) {
        pendingMessages.removeAll { $0.id == message.id }
        if lockedDrafts[message.place]?.text == message.text { lockedDrafts[message.place] = nil }
        deliveryChecks.noteDelivered(post)
        removeNotices(message.settles)
        if let notification = message.notification { Task { await markNotificationRead(notification, afterReply: true) } }
    }

    private func deliver(_ message: PendingMessage, _ delivery: Int) async -> Bool {
        guard canDeliver(message), let api = client, let connectionID = live?.connectionID else {
            let returned = pendingMessages
            returnPendingMessages()
            error = Self.messageKeptNotice
            nameConversation(of: message)
            reportUnsentReplies(returned, failed: message.id)
            reportUntriedMessages(returned, failed: message)
            return false
        }
        let attempt = deliveryAttempt(message)
        var dispatched = false
        do {
            let wireText = try wireMessage(ChatMessageText.outgoing(message.text), channelID: message.channelID)
            if let index = pendingMessages.firstIndex(where: { $0.id == message.id }) { pendingMessages[index].attempt = attempt; persistRecoverableDrafts() }
            let post = try await Self.dispatching(&dispatched) {
                try await api.sendText(channelID: message.channelID, text: wireText, connectionID: connectionID, threadID: message.rootID ?? 0)
            }
            guard delivery == connectionGeneration else { return false }
            finishDelivery(of: message, as: post)
            if let rootID = message.rootID {
                applyCanonical(post)
                returnToLatestAfterReply(in: rootID)
                await confirmThreadHeader(channelID: message.channelID, rootID: rootID, delivery, using: api)
            } else if selection == message.channelID {
                applyCanonical(post)
                returnToLatestAfterSend(from: message.reader)
            }
            return true
        } catch {
            guard delivery == connectionGeneration else { return false }
            // The live connection can show the message although the answer to its own request was lost.
            if !(error is ChatCryptoError), (error as? ChatAPIError)?.isDefiniteRefusal != true, let post = shownPost(answering: attempt, at: message.place) {
                finishDelivery(of: message, as: post)
                return true
            }
            // Locking encryption during the request discards encrypted text.
            let returned = pendingMessages, kept = returned.contains { $0.id == message.id }
            returnPendingMessages()
            if let error = error as? ChatCryptoError {
                self.error = error.errorDescription
            } else if let error = error as? ChatAPIError, error.isDefiniteRefusal {
                self.error = kept ? error.draftKeptMessage : error.message()
            } else if !dispatched {
                self.error = kept ? NativeLocalizedStrings.text("Your message was not sent. Your draft is kept.") : error.localizedDescription
            } else {
                // There is no discovered server idempotency key: never silently retry a create request.
                self.error = !kept ? NativeLocalizedStrings.text("Delivery could not be confirmed. Check recent messages before sending it again.")
                    : Self.unconfirmedDeliveryNotices[message.rootID == nil ? 0 : 1]
                if kept { noteUnconfirmedDelivery(attempt, channelID: message.channelID, rootID: message.rootID) }
            }
            nameConversation(of: message)
            reportUnsentReplies(returned, failed: message.id)
            reportUntriedMessages(returned, failed: message)
            return false
        }
    }

    /// Replying may turn a plain post into a thread root, and changes its reply count.
    private func confirmThreadHeader(channelID: Int64, rootID: Int64, _ delivery: Int, using api: ChatAPIClient) async {
        guard canRead(channelID) else { return }
        do {
            let readKey = UUID()
            canonicalReadKeys[rootID] = readKey
            let updated = try await api.post(channelID: channelID, postID: rootID)
            guard delivery == connectionGeneration else { return }
            applyCanonical(updated, readKey: readKey)
        } catch {
            guard delivery == connectionGeneration else { return }
            self.error = "Your reply was sent, but the thread header could not refresh."
        }
    }

    /// Unsent text goes in front of anything typed since, in the conversation it was written in.
    private func returnPendingMessages() {
        for message in pendingMessages.reversed() { keepAsDraft(message) }
        let returned = pendingMessages
        pendingMessages = []
        for message in returned.reversed() {
            if let earlier = message.earlier { noteUnconfirmedDelivery(earlier, channelID: message.channelID, rootID: message.rootID) }
        }
    }
    private func keepAsDraft(_ message: PendingMessage) {
        let newer = (message.rootID.map { threadDrafts[$0] } ?? drafts[message.channelID]) ?? ""
        let text = message.text(before: newer)
        if let rootID = message.rootID {
            threadDraftChannelIDs[rootID] = message.channelID
            threadDrafts[rootID] = text
            if message.encrypted { encryptedDraftThreads.insert(rootID) }
        } else {
            drafts[message.channelID] = text
            if message.encrypted { encryptedDraftChannels.insert(message.channelID) }
        }
        returnedComposerText.send(.init(channelID: message.channelID, rootID: message.rootID,
                                        length: text.utf16.count - newer.utf16.count, before: newer))
    }

}


/// Socket events and send responses may refer to the same post, or arrive out of order.
enum ChatTimeline {
    static func merge(_ existing: [ChatPost], _ updates: [ChatPost], excluding deleted: Set<Int64> = []) -> [ChatPost] {
        var byID = Dictionary(existing.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for post in updates where !deleted.contains(post.id) {
            if let previous = byID[post.id] {
                if previous.isDeletedPoll && !post.isDeletedPoll { continue }
                if !post.isDeletedPoll, previous.revisionTime > post.revisionTime { continue }
            }
            byID[post.id] = post
        }
        return byID.values.filter { !deleted.contains($0.id) }.sorted { $0.id < $1.id }
    }
}

extension NativeChatPreviewModel {
    func canBrowseReminders(channelID:Int64) -> Bool {
        connected && channels.first(where:{ $0.id == channelID })?.encrypted == false
    }
    func canRemind(_ post:ChatPost) -> Bool { canChange(post) && canBrowseReminders(channelID:post.channel_id) && !reminderBusy && ["normal","file","sticker"].contains(post.type) && post.props?.encrypted != true && ChatForwardPolicy.supportsAuthor(post,users:directory) }
    /// A reminder that already exists can still be moved or removed after the conversation becomes read-only.
    func canChangeReminder(_ post:ChatPost) -> Bool { canAct(on:post) && canBrowseReminders(channelID:post.channel_id) && !reminderBusy }
    func reminderTime(for post:ChatPost) async throws -> Double {
        guard canBrowseReminders(channelID:post.channel_id),let api = client else { throw ChatAPIError.connection }
        let expected = connectionGeneration
        let result = try await api.reminderTime(postID:post.id)
        try checkConversationSession(expected)
        guard canBrowseReminders(channelID:post.channel_id) else { throw CancellationError() };return result
    }
    func reminders(channelID:Int64) async throws -> [ChatReminder] {
        guard canBrowseReminders(channelID:channelID),let api = client else { throw ChatAPIError.connection }
        let expected = connectionGeneration
        let result = try await api.reminders(channelID:channelID)
        try checkConversationSession(expected)
        guard canBrowseReminders(channelID:channelID) else { throw CancellationError() };return result
    }
    /// Read-before-write avoids silently replacing a reminder edited in another client.
    /// A dispatched change with no exact canonical receipt is uncertain, never retried.
    @discardableResult func changeReminder(_ post: ChatPost, date: Date?, expectedTime: Double) async throws -> Double {
        try await changeReminder(post, to: date.map(ChatReminderTime.at) ?? .remove, expectedTime: expectedTime)
    }

    @discardableResult func changeReminder(_ post: ChatPost, to time: ChatReminderTime, expectedTime: Double,
                                           submittedAt: Date = Date()) async throws -> Double {
        guard expectedTime > 0 ? canChangeReminder(post) : canRemind(post),let api = client,ChatReminderTime.valid(expectedTime) else { throw ChatAPIError.connection }
        let expected = connectionGeneration
        reminderBusy = true;pendingMessageActions.insert(post.id)
        defer { if expected == connectionGeneration { reminderBusy = false;pendingMessageActions.remove(post.id) } }
        var dispatched = false
        do {
            let date: Date?
            var clock = scheduleClock ?? ChatServerClock(offset: 0)
            switch time {
            case .remove: date = nil
            case .at(let fixed): date = fixed
            case .after(let delay):
                clock = try await api.serverClock()
                try checkConversationSession(expected)
                guard canInteract, canBrowseReminders(channelID: post.channel_id) else { throw CancellationError() }
                scheduleClock = clock
                date = delay.date(from: clock.date(now: submittedAt))
            }
            let desired = try date.map { try ChatReminderTime.future($0, now: clock.date()) } ?? 0
            let current = try await api.reminderTime(postID:post.id)
            try checkConversationSession(expected)
            guard current == expectedTime else { throw ChatReminderFailure(uncertain:false,message:NativeLocalizedStrings.text("This reminder changed in another client. Refresh it before changing it.")) }
            let source = try await api.post(channelID:post.channel_id,postID:post.id,threadID:post.isReply ? post.thread_id : nil)
            try checkConversationSession(expected)
            guard source.thread_id ?? 0 == post.thread_id ?? 0,source.creator_id == post.creator_id,["normal","file","sticker"].contains(source.type),source.props?.encrypted != true,(source.delete_at ?? 0) == 0,
                  canInteract,canBrowseReminders(channelID:post.channel_id),!deletedPostIDs.contains(post.id) else { throw ChatReminderFailure(uncertain:false,message:NativeLocalizedStrings.text("This message is no longer available for a reminder.")) }
            if current == desired { return current }
            let checkedAt = clock.date()
            if let date { _ = try ChatReminderTime.future(date, now: checkedAt) }
            do {
                try await Self.dispatching(&dispatched) {
                    if let date { try await api.setReminder(postID:post.id,date:date,now:checkedAt) }
                    else { try await api.removeReminder(postID:post.id) }
                }
            } catch let error as ChatAPIError where error.mayHaveAppliedMutation {
                // A lost acknowledgement can still leave the requested time on the server.
                // Continue to the same readback used after an acknowledged write.
            }
            try checkConversationSession(expected)
            let actual = try await reminderTime(for:post)
            try checkConversationSession(expected)
            guard actual == desired else { throw ChatAPIError.invalidResponse }
            reminderRevision = UUID();return actual
        } catch {
            guard expected == connectionGeneration else { throw CancellationError() }
            if dispatched { ChatLog.unconfirmed(error) }
            if dispatched { throw ChatReminderFailure(uncertain:true,message:NativeLocalizedStrings.text("The reminder change could not be confirmed. Refresh Reminders before trying again.")) }
            throw error
        }
    }
}

extension NativeChatPreviewModel {
    /// Opening a hidden chat uses the ordinary serialized read/presence path.
    /// The official client clears hide state through Channel.enter, not Channel.show.
    func openHiddenConversation(_ channel:ChatChannel) throws {
        guard canInteract,!sending,!isEditingMessage,!channelManagementBusy,!conversationOrganizationBusy,
              channels.contains(where:{ $0.id == channel.id && $0.type == channel.type }),channel.supportsOrganization(.hide) else { throw ChatAPIError.connection }
        selectConversation(channel.id);loadSelection();hiddenConversationRoute = UUID()
    }
    func canOrganizeConversation(_ channel:ChatChannel,change:ChatConversationOrganizationChange) -> Bool {
        canInteract && !sending && !channelManagementBusy && !conversationOrganizationBusy
            && !unresolvedOrganization.contains(channel.id) && pendingChannelClosures[channel.id] == nil && !knownClosedChannelIDs.contains(channel.id) && (!change.changesVisibility || !isEditingMessage)
            && channelsByID[channel.id].map { $0.type == channel.type && $0.encrypted == channel.encrypted } == true
            && channel.supportsOrganization(change)
    }
    func refreshConversationOrganization() async throws {
        guard connected,!conversationOrganizationBusy,let api = client else { throw ChatAPIError.connection }
        let expected = connectionGeneration
        do {
            let values = try await api.channels()
            try checkConversationSession(expected)
            guard Set(values.map(\.id)).count == values.count else { throw ChatAPIError.invalidResponse }
            channels = values.sorted { title($0).localizedCaseInsensitiveCompare(title($1)) == .orderedAscending }
            unresolvedOrganization = []
        } catch {
            guard expected == connectionGeneration,!Task.isCancelled else { throw CancellationError() }
            throw error
        }
    }
    func organizeConversation(_ channel:ChatChannel,change:ChatConversationOrganizationChange) async throws {
        guard canOrganizeConversation(channel,change:change),let api = client else { throw ChatAPIError.connection }
        let expected = connectionGeneration
        conversationOrganizationBusy = true
        defer { if expected == connectionGeneration { conversationOrganizationBusy = false } }
        var dispatched = false
        do {
            let before = try await api.channels()
            try checkConversationSession(expected)
            guard Set(before.map(\.id)).count == before.count,let current = before.first(where:{ $0.id == channel.id }),current.type == channel.type,current.encrypted == channel.encrypted,current.supportsOrganization(change),
                  canInteract,!sending,(!change.changesVisibility || !isEditingMessage) else { throw ChatConversationOrganizationFailure(uncertain:false,message:NativeLocalizedStrings.text("This conversation is no longer available for that action. Refresh the conversation list.")) }
            let unchanged:Bool
            switch change { case .star:unchanged = current.is_star == channel.is_star;case .hide:unchanged = current.last_hide_at == channel.last_hide_at }
            guard unchanged else { throw ChatConversationOrganizationFailure(uncertain:false,message:NativeLocalizedStrings.text("This conversation changed in another client. Refresh the conversation list before trying again.")) }
            if !change.matches(current) { try await Self.dispatching(&dispatched) { try await api.changeConversationOrganization(channelID:channel.id,change:change) } }
            try checkConversationSession(expected)
            let after = try await ChatConfirmation.settled(after:dispatched) {
                let after = try await api.channels()
                try checkConversationSession(expected)
                guard Set(after.map(\.id)).count == after.count,let confirmed = after.first(where:{ $0.id == channel.id }),confirmed.type == channel.type,confirmed.encrypted == channel.encrypted,change.matches(confirmed) else { throw ChatAPIError.invalidResponse }
                return after
            }
            channels = after.sorted { title($0).localizedCaseInsensitiveCompare(title($1)) == .orderedAscending }
            if change == .hide,selection == channel.id {
                // Drafts are keyed by conversation and retained when leaving the hidden chat.
                leaveSelectedConversation(toPrevious: true)
            }
        } catch {
            guard expected == connectionGeneration else { throw CancellationError() }
            if dispatched { ChatLog.unconfirmed(error) }
            if dispatched { unresolvedOrganization.insert(channel.id);throw ChatConversationOrganizationFailure(uncertain:true,message:NativeLocalizedStrings.text("The conversation change could not be confirmed. Refresh the conversation list before trying again.")) }
            throw error
        }
    }
    func performConversationOrganization(_ channel:ChatChannel,change:ChatConversationOrganizationChange) async {
        let expected = connectionGeneration;error = nil
        do { try await organizeConversation(channel,change:change) }
        catch is CancellationError { }
        catch { if expected == connectionGeneration { self.error = error.localizedDescription } }
    }
}

extension NativeChatPreviewModel {
    func canPreviewDiscoveredChannel(_ channel:ChatChannel) -> Bool {
        connected && !channelManagementBusy && channel.canJoinUnencryptedPublic
    }
    /// Read-only browser scope: no selection, presence, read receipts, badges or drafts change.
    func previewDiscoveredChannel(_ channel:ChatChannel) async throws -> ChatChannelPreviewSnapshot {
        guard canPreviewDiscoveredChannel(channel),let api = client else { throw ChatAPIError.connection }
        let expected = connectionGeneration
        let current = try await freshPreviewChannelScope(channel,expected:expected)
        let posts = try await api.publicChannelPreviewPosts(current)
        try checkConversationSession(expected)
        let confirmed = try await freshPreviewChannelScope(channel,expected:expected)
        return ChatChannelPreviewSnapshot(channel:confirmed,posts:posts,accountGeneration:expected)
    }
    private func freshPreviewChannelScope(_ channel:ChatChannel,expected:Int) async throws -> ChatChannel {
        try checkConversationSession(expected)
        guard channel.canJoinUnencryptedPublic,!channelManagementBusy,let api = client else { throw ChatAPIError.connection }
        let available = try await api.unjoinedChannels()
        try checkConversationSession(expected)
        guard !channelManagementBusy,let current = available.first(where:{ $0.id == channel.id }),current.canJoinUnencryptedPublic else {
            throw ChatTransferError(interfaceKey:"This channel changed or is no longer available. Refresh channels before previewing.")
        }
        return current
    }
    func previewChannelMemberIDs(_ snapshot:ChatChannelPreviewSnapshot) async throws -> [Int64] {
        let expected = snapshot.accountGeneration
        _ = try await freshPreviewChannelScope(snapshot.channel,expected:expected)
        guard let api = client else { throw ChatAPIError.connection }
        let ids = try await api.members(channelID:snapshot.channel.id)
        try checkConversationSession(expected)
        guard ids.count <= 100_000,Set(ids).count == ids.count,ids.allSatisfy({ $0 > 0 }) else { throw ChatAPIError.invalidResponse }
        _ = try await freshPreviewChannelScope(snapshot.channel,expected:expected)
        return ids.sorted()
    }
    func previewChannelThumbnail(_ snapshot:ChatChannelPreviewSnapshot,postID:Int64) async throws -> NSImage {
        let expected = snapshot.accountGeneration
        try checkConversationSession(expected)
        guard let listed = snapshot.posts.first(where:{ $0.id == postID }),listed.channel_id == snapshot.channel.id,
              !listed.isDeletedPoll,listed.file_props?.is_image == true,(listed.delete_at ?? 0) == 0,listed.props?.encrypted != true else { throw ChatAPIError.invalidResponse }
        _ = try await freshPreviewChannelScope(snapshot.channel,expected:expected)
        guard let api = client else { throw ChatAPIError.connection }
        let current = try await api.post(channelID:snapshot.channel.id,postID:postID)
        try checkConversationSession(expected)
        guard !current.isDeletedPoll,current.file_props?.is_image == true,(current.delete_at ?? 0) == 0,current.props?.encrypted != true else { throw ChatAPIError.invalidResponse }
        let bytes = try await api.thumbnail(postID:postID)
        guard let thumbnail = await NativeInlineImagePreview.load(bytes) else { throw ChatAPIError.invalidResponse }
        try checkConversationSession(expected)
        _ = try await freshPreviewChannelScope(snapshot.channel,expected:expected)
        return thumbnail.image
    }
    func previewLinkCards(_ snapshot:ChatChannelPreviewSnapshot,postID:Int64) -> [ChatIndexedLinkPreview] {
        guard connected,snapshot.accountGeneration == accountGeneration,snapshot.channel.canJoinUnencryptedPublic,
              let post = snapshot.posts.first(where:{ $0.id == postID && $0.channel_id == snapshot.channel.id }),
              !deletedPostIDs.contains(postID) else { return [] }
        return ChatLinkPreviewPolicy.cards(in:post,hidden:hidesLinkPreviews)
    }
    func previewChannelLinkAsset(_ snapshot:ChatChannelPreviewSnapshot,postID:Int64,index:Int,asset:ChatLinkPreviewAsset) async throws -> NSImage {
        let expected = snapshot.accountGeneration,preference = displaySettingsRevision
        try checkConversationSession(expected)
        guard let item = previewLinkCards(snapshot,postID:postID).first(where:{ $0.index == index }),
              let assetURL = asset.url(in:item.preview),ChatMessageLinks.webURL(assetURL) != nil else { throw ChatAPIError.invalidResponse }
        _ = try await freshPreviewChannelScope(snapshot.channel,expected:expected)
        guard let api = client else { throw ChatAPIError.connection }
        let current = try await api.post(channelID:snapshot.channel.id,postID:postID)
        try checkConversationSession(expected)
        guard displaySettingsRevision == preference,
              ChatLinkPreviewPolicy.cards(in:current,hidden:hidesLinkPreviews).contains(where:{
                  $0.index == index && $0.preview.url == item.preview.url && asset.url(in:$0.preview) == assetURL
              }) else { throw ChatAPIError.invalidResponse }
        let bytes = try await api.linkPreviewImageData(postID:postID,imageURL:assetURL)
        try checkConversationSession(expected)
        _ = try await freshPreviewChannelScope(snapshot.channel,expected:expected)
        guard displaySettingsRevision == preference,
              previewLinkCards(snapshot,postID:postID).contains(where:{ $0.index == index }),
              let image = await NativeImagePreview.load(bytes,maximumPixelSize:asset == .favicon ? 32 : 640) else { throw ChatAPIError.invalidResponse }
        try Task.checkCancellation();try checkConversationSession(expected)
        guard displaySettingsRevision == preference,previewLinkCards(snapshot,postID:postID).contains(where:{ $0.index == index }) else { throw ChatAPIError.invalidResponse }
        return image
    }
    private func messageContainsLink(_ destination:URL,post:ChatPost,channel:ChatChannel,source:ChatMessageLinkSource) -> Bool {
        guard post.id > 0,post.channel_id == channel.id,post.type != "system" || post.system_props?.commandResponse != nil,(post.delete_at ?? 0) == 0,!deletedPostIDs.contains(post.id),channel.encrypted || post.props?.encrypted != true else { return false }
        switch source {
        case .body:
            guard let text = try? encryption.message(post.message,channel:channel) else { return false }
            return ChatMessageLinks.renderedDestinations(text).contains(destination)
        case .botText(let text):
            return (post.system_props?.commandResponse == text || botAttachments(for:post).contains { $0.text == text }) && ChatMessageLinks.renderedDestinations(text).contains(destination)
        case .card(let index):
            return !channel.encrypted && ChatLinkPreviewPolicy.cards(in:post,hidden:hidesLinkPreviews).contains { $0.index == index && $0.preview.url.flatMap(ChatMessageLinks.webURL) == destination }
        case .pollOption(let text):
            return !post.isDeletedPoll && post.props?.vote?.choices.contains { $0.text == text } == true && ChatMessageLinks.detectedWebLinks(in:text).contains { $0.url == destination }
        case .library(let rawURL):
            return !channel.encrypted && ChatMessageLinks.webURL(rawURL) == destination && (post.url_props ?? []).contains { ChatLinkLibrary.matches($0.url, rawURL) }
        }
    }
    func messageLinkIntent(_ post:ChatPost,destination:URL,source:ChatMessageLinkSource) throws -> ChatMessageLinkReview {
        try checkConversationSession(accountGeneration)
        guard ChatMessageLinks.messageURL(destination.absoluteString) == destination,canRead(post.channel_id),
              let channel = channels.first(where:{ $0.id == post.channel_id }),channel.is_closed != true,channel.is_joined != false,(channel.hide_global_at ?? 0) == 0 else { throw ChatAPIError.invalidResponse }
        let known = knownLinkPost(for: post)
        let current: ChatPost?
        if case .library = source { current = libraryLinkSource(post, known: known) } else { current = known }
        guard let current, (current.thread_id ?? 0) == (post.thread_id ?? 0),messageContainsLink(destination,post:post,channel:channel,source:source),messageContainsLink(destination,post:current,channel:channel,source:source) else {
            throw ChatTransferError(interfaceKey:"This link changed or is no longer available. Refresh the message before opening it.")
        }
        let shown:String
        switch source { case .body:shown = messageText(current);case .botText(let text):shown = text;default:shown = "" }
        return .init(post:post,channel:channel,destination:destination,source:source,accountGeneration:accountGeneration,keyGeneration:encryptionGeneration,requiresConfirmation:ChatMessageLinks.isDisguised(destination,in:shown) || post.props?.safe_url == false || known.props?.safe_url == false || ChatMessageLinks.applicationURL(destination.absoluteString) != nil,flaggedByServer:post.props?.safe_url == false || known.props?.safe_url == false)
    }
    func openMessageLink(_ review:ChatMessageLinkReview,allowUnsafe:Bool = false,open:(URL)->Bool = { NSWorkspace.shared.open($0) }) async throws -> ChatMessageLinkOpenResult {
        let expected = review.accountGeneration
        func check() throws {
            try checkConversationSession(expected)
            guard !review.channel.encrypted || review.keyGeneration == encryptionGeneration else { throw CancellationError() }
            let local = try messageLinkIntent(review.post,destination:review.destination,source:review.source)
            guard local.channel.type == review.channel.type,local.channel.encrypted == review.channel.encrypted,local.channel.channel_key_enc == review.channel.channel_key_enc else { throw CancellationError() }
        }
        try check()
        guard let api = client else { throw ChatAPIError.connection }
        func freshScope() async throws {
            let available = try await api.channels();try check()
            guard available.contains(where:{ $0.id == review.channel.id && $0.type == review.channel.type && $0.encrypted == review.channel.encrypted && $0.channel_key_enc == review.channel.channel_key_enc && $0.is_closed != true && $0.is_joined != false && ($0.hide_global_at ?? 0) == 0 }) else { throw ChatTransferError(interfaceKey:"This conversation is no longer available. Refresh before opening its links.") }
        }
        try await freshScope()
        let current = try await api.post(channelID:review.post.channel_id,postID:review.post.id,threadID:review.post.isReply ? review.post.thread_id : nil)
        try check();try await freshScope()
        guard current.isReply == review.post.isReply,(current.thread_id ?? 0) == (review.post.thread_id ?? 0) else { throw ChatAPIError.invalidResponse }
        let fresh = try messageLinkIntent(current,destination:review.destination,source:review.source)
        if fresh.requiresConfirmation && !(allowUnsafe && review.requiresConfirmation && (!fresh.flaggedByServer || review.flaggedByServer)) { return .confirmation(fresh) }
        try check()
        guard open(review.destination) else { throw ChatMessageLinks.applicationURL(review.destination.absoluteString) != nil ? ChatTransferError(interfaceKey:"LINE could not be opened. Check that LINE is installed and try again.") : ChatTransferError(interfaceKey:"The website could not be opened. Check your default browser and try again.") }
        return .opened
    }
    func previewLinkIntent(_ snapshot:ChatChannelPreviewSnapshot,postID:Int64,destination:URL,source:ChatPreviewLinkSource) throws -> ChatPreviewLinkReview {
        try checkConversationSession(snapshot.accountGeneration)
        guard snapshot.channel.canJoinUnencryptedPublic,ChatMessageLinks.messageURL(destination.absoluteString) == destination,
              let post = snapshot.posts.first(where:{ $0.id == postID && $0.channel_id == snapshot.channel.id }),!deletedPostIDs.contains(postID),
              ChatChannelPreviewContent.containsDestination(destination,in:post,source:source,hideCards:hidesLinkPreviews) else { throw ChatAPIError.invalidResponse }
        return ChatPreviewLinkReview(snapshot:snapshot,postID:postID,destination:destination,source:source,requiresConfirmation:ChatMessageLinks.isDisguised(destination,in:post.message) || post.props?.safe_url == false || ChatMessageLinks.applicationURL(destination.absoluteString) != nil,flaggedByServer:post.props?.safe_url == false)
    }
    /// Revalidate at each open, including after a flagged-link confirmation. Never opens a NAS API URL.
    func openPreviewLink(_ review:ChatPreviewLinkReview,allowUnsafe:Bool = false,
                         open:(URL)->Bool = { NSWorkspace.shared.open($0) }) async throws -> ChatPreviewLinkOpenResult {
        let expected = review.snapshot.accountGeneration
        _ = try previewLinkIntent(review.snapshot,postID:review.postID,destination:review.destination,source:review.source)
        _ = try await freshPreviewChannelScope(review.snapshot.channel,expected:expected)
        guard let api = client else { throw ChatAPIError.connection }
        let current = try await api.post(channelID:review.snapshot.channel.id,postID:review.postID)
        try checkConversationSession(expected)
        _ = try await freshPreviewChannelScope(review.snapshot.channel,expected:expected)
        guard !deletedPostIDs.contains(review.postID),
              ChatChannelPreviewContent.containsDestination(review.destination,in:current,source:review.source,hideCards:hidesLinkPreviews) else {
            throw ChatTransferError(interfaceKey:"This link changed or is no longer available. Refresh the preview before opening it.")
        }
        let fresh = ChatPreviewLinkReview(snapshot:review.snapshot,postID:review.postID,destination:review.destination,source:review.source,requiresConfirmation:ChatMessageLinks.isDisguised(review.destination,in:current.message) || current.props?.safe_url == false || ChatMessageLinks.applicationURL(review.destination.absoluteString) != nil,flaggedByServer:current.props?.safe_url == false)
        if fresh.requiresConfirmation && !(allowUnsafe && review.requiresConfirmation && (!fresh.flaggedByServer || review.flaggedByServer)) { return .confirmation(fresh) }
        try checkConversationSession(expected)
        guard open(review.destination) else { throw ChatMessageLinks.applicationURL(review.destination.absoluteString) != nil ? ChatTransferError(interfaceKey:"LINE could not be opened. Check that LINE is installed and try again.") : ChatTransferError(interfaceKey:"The website could not be opened. Check your default browser and try again.") }
        return .opened
    }
    func canJoinDiscoveredChannel(_ channel:ChatChannel) -> Bool {
        canInteract && !sending && !channelManagementBusy && !conversationOrganizationBusy && !isEditingMessage
            && !unresolvedMembership.contains(channel.id) && channel.canJoinUnencryptedPublic && channelPermissions?.allows("channel_join") == true
    }
    func canLeaveDiscoveredChannel(_ channel:ChatChannel) -> Bool {
        canInteract && !sending && !channelManagementBusy && !conversationOrganizationBusy && !isEditingMessage
            && !unresolvedMembership.contains(channel.id) && channel.canLeaveNamed && channelPermissions?.allows("channel_disjoin") == true
    }
    /// Refresh both membership scopes before unlocking any uncertain membership action.
    func channelDiscovery() async throws -> [ChatChannel] {
        guard connected,!channelManagementBusy,let api = client else { throw ChatAPIError.connection }
        let expected = connectionGeneration
        do {
            let permissions = try await api.channelPermissions()
            try checkConversationSession(expected)
            let available = try await api.unjoinedChannels()
            try checkConversationSession(expected)
            let joined = try await api.channels()
            try checkConversationSession(expected)
            guard Set(joined.map(\.id)).count == joined.count,Set(joined.map(\.id)).isDisjoint(with:Set(available.map(\.id))) else { throw ChatAPIError.invalidResponse }
            channelPermissions = permissions
            channels = joined.sorted { title($0).localizedCaseInsensitiveCompare(title($1)) == .orderedAscending }
            unresolvedMembership = []
            if let id = selection,!joined.contains(where:{ $0.id == id }) { leaveSelectedConversation() }
            return available.filter { ["public","private"].contains($0.type) && $0.is_closed != true && ($0.hide_global_at ?? 0) == 0 }
                .sorted { title($0).localizedCaseInsensitiveCompare(title($1)) == .orderedAscending }
        } catch {
            guard expected == connectionGeneration,!Task.isCancelled else { throw CancellationError() };throw error
        }
    }
    @discardableResult func joinDiscoveredChannel(_ channel:ChatChannel) async throws -> ChatChannel {
        guard canJoinDiscoveredChannel(channel),let api = client else { throw ChatAPIError.connection }
        let expected = connectionGeneration
        channelManagementBusy = true
        defer { if expected == connectionGeneration { channelManagementBusy = false } }
        var dispatched = false
        do {
            let permissions = try await api.channelPermissions()
            try checkConversationSession(expected)
            guard permissions.allows("channel_join") else { throw ChatTransferError(interfaceKey:"Your server permissions no longer allow joining channels.") }
            let available = try await api.unjoinedChannels()
            try checkConversationSession(expected)
            guard let current = available.first(where:{ $0.id == channel.id }),current.canJoinUnencryptedPublic,canInteract,!sending,!isEditingMessage else { throw ChatTransferError(interfaceKey:"This channel changed or is no longer available. Refresh channels before joining.") }
            try await Self.dispatching(&dispatched) { try await api.joinPublicChannel(current) }
            try checkConversationSession(expected)
            let (after,joined) = try await ChatConfirmation.settled(after:dispatched) {
                let after = try await api.channels()
                try checkConversationSession(expected)
                guard Set(after.map(\.id)).count == after.count,let joined = after.first(where:{ $0.id == channel.id }),joined.is_joined == true,joined.type == "public",!joined.encrypted else { throw ChatAPIError.invalidResponse }
                return (after,joined)
            }
            channels = after.sorted { title($0).localizedCaseInsensitiveCompare(title($1)) == .orderedAscending }
            selection = joined.id;loadSelection();return joined
        } catch {
            guard expected == connectionGeneration else { throw CancellationError() }
            if dispatched { ChatLog.unconfirmed(error) }
            if dispatched { unresolvedMembership.insert(channel.id);throw ChatChannelMembershipFailure(uncertain:true,message:NativeLocalizedStrings.text("Joining could not be confirmed. Refresh Browse channels before trying again.")) };throw error
        }
    }
    func leaveDiscoveredChannel(_ channel:ChatChannel) async throws {
        guard canLeaveDiscoveredChannel(channel),let api = client else { throw ChatAPIError.connection }
        let expected = connectionGeneration
        channelManagementBusy = true
        defer { if expected == connectionGeneration { channelManagementBusy = false } }
        var dispatched = false
        do {
            let permissions = try await api.channelPermissions()
            try checkConversationSession(expected)
            guard permissions.allows("channel_disjoin") else { throw ChatTransferError(interfaceKey:"Your server permissions no longer allow leaving channels.") }
            let before = try await api.channels()
            try checkConversationSession(expected)
            guard Set(before.map(\.id)).count == before.count,let current = before.first(where:{ $0.id == channel.id }),current.type == channel.type,current.encrypted == channel.encrypted,(!channel.encrypted || current.channel_key_enc == channel.channel_key_enc),current.canLeaveNamed,canInteract,!sending,!isEditingMessage else { throw ChatTransferError(interfaceKey:"This channel changed or is no longer joined. Refresh channels before leaving.") }
            try await Self.dispatching(&dispatched) { try await api.disjoinNamedChannel(current) }
            try checkConversationSession(expected)
            let after = try await ChatConfirmation.settled(after:dispatched) {
                let after = try await api.channels()
                try checkConversationSession(expected)
                guard Set(after.map(\.id)).count == after.count,!after.contains(where:{ $0.id == channel.id }) else { throw ChatAPIError.invalidResponse }
                return after
            }
            channels = after.sorted { title($0).localizedCaseInsensitiveCompare(title($1)) == .orderedAscending }
            if selection == channel.id { leaveSelectedConversation() }
        } catch {
            guard expected == connectionGeneration else { throw CancellationError() }
            if dispatched { ChatLog.unconfirmed(error) }
            if dispatched { unresolvedMembership.insert(channel.id);throw ChatChannelMembershipFailure(uncertain:true,message:NativeLocalizedStrings.text("Leaving could not be confirmed. Refresh Browse channels before trying again.")) };throw error
        }
    }
}

extension NativeChatPreviewModel {
    var isVerifiedAdministrator: Bool {
        guard let status = administratorStatus, status.isAdministrator,
              administratorStatusGeneration == accountGeneration,
              let userID = currentUserID, administratorStatusUserID == userID,
              directory.filter({ $0.user_id == userID && $0.username == status.username }).count == 1 else { return false }
        return true
    }
    private func resetAdministratorStatus() {
        administratorReadRevision = UUID()
        administratorStatus = nil; administratorStatusGeneration = nil; administratorStatusUserID = nil
    }
    @discardableResult func refreshAdministratorStatus() async throws -> Bool {
        guard connected, let api = client, let userID = currentUserID,
              let username = directory.first(where: { $0.user_id == userID })?.username, !username.isEmpty else {
            resetAdministratorStatus(); throw ChatAPIError.connection
        }
        let epoch = accountGeneration, revision = UUID()
        administratorReadRevision = revision
        do {
            let status = try await api.administratorStatus(expectedUsername: username)
            try checkConversationSession(epoch)
            guard client === api, administratorReadRevision == revision, currentUserID == userID,
                  directory.filter({ $0.user_id == userID && $0.username == username }).count == 1 else { throw CancellationError() }
            administratorStatus = status; administratorStatusGeneration = epoch; administratorStatusUserID = userID
            return status.isAdministrator
        } catch {
            // Retired reads must not reach caller error cleanup, which may
            // otherwise clear a newer authority snapshot for the same account.
            guard epoch == accountGeneration, administratorReadRevision == revision else { throw CancellationError() }
            resetAdministratorStatus()
            throw error
        }
    }
    func hasChannelDetailsEditingAuthority(_ channel: ChatChannel) -> Bool {
        channel.supportsDetailsEditing && (channel.id > 2 || isVerifiedAdministrator)
            && channels.contains(where: { $0.hasSameDetailsScope(as: channel) })
            && channelPermissions?.allows("channel_set") == true
    }
    func canEditChannelDetails(_ channel:ChatChannel) -> Bool {
        // The conversation behind the dialog can be blocked while another one is being edited.
        connected && liveStatus == .live && pendingChannelClosures[channel.id] == nil && !knownClosedChannelIDs.contains(channel.id) && !sending && !channelManagementBusy && !conversationOrganizationBusy
            && !unresolvedChannelDetails.contains(channel.id) && hasChannelDetailsEditingAuthority(channel)
    }
    var archiveContentEpoch:Int { encryptionGeneration }
    /// Locking or unlocking changes nothing in an archive that is not encrypted.
    func archiveContentEpoch(of archive:ChatArchive) -> Int { archive.props.channel.encrypted ? encryptionGeneration : 0 }
    func canReadArchive(_ archive:ChatArchive) -> Bool {
        connected && archive.isReadable && (!archive.props.channel.encrypted || (try? encryption.key(for:archive.props.channel)) != nil)
    }
    private func archiveKey(_ archive:ChatArchive) throws -> Data? {
        guard connected,archive.isReadable else { throw ChatAPIError.invalidResponse }
        return archive.props.channel.encrypted ? try encryption.key(for:archive.props.channel) : nil
    }
    private func checkArchiveContent(_ archive:ChatArchive,account:Int,keyEpoch:Int) throws {
        try Task.checkCancellation();try checkConversationSession(account)
        guard canReadArchive(archive),!archive.props.channel.encrypted || encryptionGeneration == keyEpoch else { throw CancellationError() }
    }
    func archiveMessageText(_ post:ChatPost,archive:ChatArchive,replyAuthorID:Int64? = nil) -> String {
        guard canReadArchive(archive),post.channel_id == archive.props.channel.id else { return "Encrypted archive is locked" }
        if post.type == "system" { return systemEventText(post, archivedChannel: archive.props.channel, replyAuthorID: replyAuthorID) }
        return (try? encryption.message(post.message,channel:archive.props.channel)) ?? "Could not decrypt this archived message"
    }
    func archiveFilename(_ post:ChatPost,archive:ChatArchive) -> String {
        guard canReadArchive(archive),post.channel_id == archive.props.channel.id,let name = post.file_props?.name else { return "Encrypted attachment" }
        guard let decoded = try? encryption.filename(name,channel:archive.props.channel) else { return "Encrypted attachment" }
        return ChatMultipartBody.safeFilename(ChatMultipartBody.withoutDirectionControls(decoded))
    }
    func canOpenArchiveAttachment(_ post:ChatPost,archive:ChatArchive) -> Bool {
        canReadArchive(archive) && post.id > 0 && post.channel_id == archive.props.channel.id && ["file", "vote"].contains(post.type) && !post.isDeletedPoll && post.file_props != nil && (post.delete_at ?? 0) == 0 &&
        (archive.props.channel.encrypted || post.props?.encrypted != true)
    }
    func isArchiveImage(_ post: ChatPost, archive: ChatArchive) -> Bool {
        guard canOpenArchiveAttachment(post,archive:archive), post.id >= archive.post_id_start,
              post.id <= archive.post_id_end else { return false }
        if post.file_props?.is_image == true { return true }
        guard archive.props.channel.encrypted else { return false }
        let ext = (archiveFilename(post,archive:archive) as NSString).pathExtension
        return UTType(filenameExtension:ext)?.conforms(to:.image) == true
    }

    /// Use the archive reader's raw message cursor, including pages without images.
    /// Keep the intervening rows so Show message can return to the same archive reader.
    func adjacentArchiveImage(kind: ChatArchiveKind, name: String, archive: ChatArchive, from anchor: Int64,
                              direction: ChatArchivePageDirection, threadID: Int64?) async throws -> (posts: [ChatPost], image: ChatPost?, exhausted: Bool) {
        let account = connectionGeneration, epoch = encryptionGeneration
        let limit = direction == .older ? max(archive.post_id_start,threadID ?? 0) : archive.post_id_end
        var cursor = anchor
        var rows: [ChatPost] = []
        try checkArchiveContent(archive,account:account,keyEpoch:epoch)
        guard anchor > 0, anchor >= max(archive.post_id_start,threadID ?? 0), anchor <= archive.post_id_end else { throw ChatAPIError.invalidResponse }
        while cursor != limit {
            let page = try await loadArchivePosts(kind:kind,name:name,archive:archive,anchor:cursor,direction:direction,threadID:threadID)
            try checkArchiveContent(archive,account:account,keyEpoch:epoch)
            guard let boundary = direction.boundary(of:page) else { break }
            guard direction == .older ? boundary < cursor : boundary > cursor else { throw ChatAPIError.invalidResponse }
            rows.append(contentsOf:page)
            cursor = boundary
            let matches: (ChatPost) -> Bool = { post in
                post.isReply == (threadID != nil) && self.isArchiveImage(post,archive:archive)
            }
            if let image = direction == .older ? page.last(where:matches) : page.first(where:matches) {
                return (rows,image,cursor == limit)
            }
        }
        return (rows,nil,true)
    }

    func loadArchiveNames(kind:ChatArchiveKind) async throws -> [String] {
        guard connected,let api = client else { throw ChatAPIError.connection }
        let expected = connectionGeneration
        let names = try await api.archiveNames(kind:kind)
        try checkConversationSession(expected)
        if kind == .public {
            do { _ = try await refreshAdministratorStatus() }
            catch is CancellationError { throw CancellationError() }
            catch { /* Archives remain browsable without deletion authority. */ }
            try checkConversationSession(expected)
        }
        return names
    }
    func loadArchives(kind:ChatArchiveKind,name:String) async throws -> [ChatArchive] {
        guard connected,let api = client else { throw ChatAPIError.connection }
        let expected = connectionGeneration
        let values = try await api.archives(kind:kind,name:name)
        try checkConversationSession(expected)
        return values
    }
    func canReviewArchiveDeletion(kind: ChatArchiveKind) -> Bool {
        connected && (kind != .public || isVerifiedAdministrator)
    }
    private func requirePublicArchiveAdministrator() async throws {
        guard try await refreshAdministratorStatus(), isVerifiedAdministrator else {
            throw ChatTransferError(interfaceKey:"Administrator access is required to delete public archives. No deletion was sent.")
        }
    }
    func prepareArchiveDeletion(_ archive: ChatArchive, kind: ChatArchiveKind, name: String) async throws -> ChatArchiveDeletionPreparation {
        guard connected, let api = client else { throw ChatAPIError.connection }
        let expected = accountGeneration
        if kind == .public { try await requirePublicArchiveAdministrator(); try checkConversationSession(expected) }
        return try await archiveDeletions.prepare(archive: archive, kind: kind, name: name, accountGeneration: expected,
            load: { try await api.archives(kind: $0, name: $1) },
            checkCurrent: { [self] in try checkConversationSession(expected) })
    }
    func deleteArchive(_ preparation: ChatArchiveDeletionPreparation) async throws {
        guard connected, preparation.accountGeneration == accountGeneration, let api = client else { throw ChatAPIError.connection }
        let expected = accountGeneration
        var needsAuthorityCheck = preparation.kind == .public
        try await archiveDeletions.delete(preparation,
            load: { [self] kind, name in
                let values = try await api.archives(kind:kind,name:name)
                try checkConversationSession(expected)
                // The first load is the final fresh preflight, before a receipt
                // is saved or the delete request is dispatched. Later loads
                // only establish canonical absence and never replay deletion.
                if needsAuthorityCheck {
                    try await requirePublicArchiveAdministrator(); try checkConversationSession(expected)
                    needsAuthorityCheck = false
                }
                return values
            }, dispatch: { try await api.deleteArchive(id: $0) },
            checkCurrent: { [self] in try checkConversationSession(expected) })
    }
    func checkArchiveDeletion(_ record: ChatArchiveDeletionRecord) async throws -> Bool {
        guard connected, let api = client else { throw ChatAPIError.connection }
        let expected = accountGeneration
        return try await archiveDeletions.checkOutcome(record,
            load: { try await api.archives(kind: $0, name: $1) },
            checkCurrent: { [self] in try checkConversationSession(expected) })
    }
    private func freshArchiveScopes(kind:ChatArchiveKind,name:String,scopes:[ChatArchive],expected:Int) async throws -> [ChatArchive] {
        guard connected,let api = client,!scopes.isEmpty,Set(scopes.map(\.id)).count == scopes.count else { throw ChatAPIError.connection }
        let current = try await api.archives(kind:kind,name:name)
        try checkConversationSession(expected)
        return try scopes.map { old in
            guard let value = current.first(where:{ $0.id == old.id }),value.isReadable,value.hasSameContentScope(as:old) else { throw ChatAPIError.invalidResponse }
            guard canReadArchive(value) else { throw ChatCryptoError.invalidKey }
            return value
        }
    }
    func searchArchivedMessages(kind:ChatArchiveKind,name:String,scopes:[ChatArchive],query:String,collection:ChatArchiveCollection,filters:ChatSearchFilters = .init(),offset:Int = 0) async throws -> ChatArchiveSearchResult {
        guard connected,let api = client else { throw ChatAPIError.connection }
        let expected = connectionGeneration,keyEpoch = encryptionGeneration
        let fresh = try await freshArchiveScopes(kind:kind,name:name,scopes:scopes,expected:expected)
        for scope in fresh { try checkArchiveContent(scope,account:expected,keyEpoch:keyEpoch) }
        let result = try await api.searchArchives(scopes:fresh,query:query,collection:collection,filters:filters,offset:offset)
        for scope in scopes { try checkArchiveContent(scope,account:expected,keyEpoch:keyEpoch) }
        return result
    }
    func archivedMessageContext(kind:ChatArchiveKind,name:String,match:ChatArchiveMatch) async throws -> (root:ChatPost?,posts:[ChatPost]) {
        guard connected,let api = client else { throw ChatAPIError.connection }
        let expected = connectionGeneration,keyEpoch = encryptionGeneration
        let scopes = try await freshArchiveScopes(kind:kind,name:name,scopes:[match.archive],expected:expected)
        let archive = scopes[0]
        try checkArchiveContent(archive,account:expected,keyEpoch:keyEpoch)
        let isReply = match.post.isReply
        let threadID = isReply ? match.post.thread_id : nil
        var root:ChatPost?
        if let threadID {
            let roots = try await api.archiveContext(archive,postID:threadID,exact:true)
            for scope in scopes { try checkArchiveContent(scope,account:expected,keyEpoch:keyEpoch) }
            guard let original = roots.first(where:{ $0.id == threadID }),!original.isReply else { throw ChatAPIError.invalidResponse };root = original
        }
        let posts = try await api.archiveContext(archive,postID:match.post.id,threadID:threadID)
        for scope in scopes { try checkArchiveContent(scope,account:expected,keyEpoch:keyEpoch) }
        return (root,posts.filter { $0.id != root?.id })
    }

    /// The message an archived notice refers to. Nil means this archive period does not hold it any more.
    func archivedNoticeSource(_ reference:ChatNoticeReference,archive:ChatArchive) async throws -> ChatPost? {
        guard connected,let api = client else { throw ChatAPIError.connection }
        let expected = connectionGeneration,keyEpoch = encryptionGeneration
        try checkArchiveContent(archive,account:expected,keyEpoch:keyEpoch)
        let period = archive.post_id_start...archive.post_id_end
        guard reference.channelID == archive.props.channel.id,period.contains(reference.postID),reference.threadID.map(period.contains) != false else { return nil }
        let source = try await api.archivedMessage(archive,postID:reference.postID,threadID:reference.threadID)
        try checkArchiveContent(archive,account:expected,keyEpoch:keyEpoch)
        return source.flatMap { $0.canExplainArchivedNotice(reference) ? $0 : nil }
    }

    private func validatedArchiveAttachment(kind:ChatArchiveKind,name:String,archive:ChatArchive,post:ChatPost,expected:Int,keyEpoch:Int,
                                           beforeTransfer: ChatPost? = nil) async throws -> ChatPost {
        try checkArchiveContent(archive,account:expected,keyEpoch:keyEpoch)
        guard connected,let api = client,canOpenArchiveAttachment(post,archive:archive) else { throw ChatAPIError.invalidResponse }
        let scopes = try await freshArchiveScopes(kind:kind,name:name,scopes:[archive],expected:expected)
        try checkArchiveContent(archive,account:expected,keyEpoch:keyEpoch)
        if post.isReply, let rootID = post.thread_id {
            let roots = try await api.archiveContext(scopes[0], postID: rootID, exact: true)
            try checkArchiveContent(archive, account: expected, keyEpoch: keyEpoch)
            guard let root = roots.first(where: { $0.id == rootID }), (root.delete_at ?? 0) == 0 else {
                throw ChatAPIError.invalidResponse
            }
        }
        let posts = try await api.archiveContext(scopes[0],postID:post.id,threadID:post.isReply ? post.thread_id : nil,exact:true)
        try checkArchiveContent(archive,account:expected,keyEpoch:keyEpoch)
        guard let canonical = posts.first(where:{ $0.id == post.id }),canOpenArchiveAttachment(canonical,archive:archive),
              samePreviewAttachment(post, canonical), canonical.file_props?.is_image == post.file_props?.is_image,
              canonical.file_props?.type == post.file_props?.type else { throw ChatAPIError.invalidResponse }
        // An archive list row can omit the file ID supplied by the exact post lookup.
        if let beforeTransfer, !samePreviewAttachment(beforeTransfer, canonical) { throw ChatAPIError.invalidResponse }
        return canonical
    }
    func archivedAttachmentPreview(kind:ChatArchiveKind,name:String,archive:ChatArchive,post:ChatPost,maximumBytes:Int,expectedAccount:Int) async throws -> Data {
        guard let api = client,maximumBytes > 0,maximumBytes <= 128 * 1024 * 1024 else { throw ChatAPIError.connection }
        let keyEpoch = encryptionGeneration,key = try archiveKey(archive)
        let canonical = try await validatedArchiveAttachment(kind:kind,name:name,archive:archive,post:post,expected:expectedAccount,keyEpoch:keyEpoch)
        guard (canonical.file_props?.size ?? 0) <= Int64(maximumBytes + (key == nil ? 0 : 40)) else { throw ChatTransferError(interfaceKey:"This attachment is too large to preview. Save the original to open it.") }
        let bytes = try await api.documentPreviewData(postID:canonical.id,maximumBytes:maximumBytes,decryptionKey:key)
        _ = try await validatedArchiveAttachment(kind:kind,name:name,archive:archive,post:post,expected:expectedAccount,keyEpoch:keyEpoch,beforeTransfer:canonical)
        return bytes
    }
    /// Returns where the file is. Unless the person `chosen` this place, a file that is there already stays.
    @discardableResult func saveArchivedAttachment(kind: ChatArchiveKind, name: String, archive: ChatArchive, post: ChatPost, to destination: URL, chosen: Bool = true, expectedAccount: Int) async throws -> URL {
        guard expectedAccount == connectionGeneration, let api = client, ChatSavedDownloadFile.validDestination(destination) else { throw ChatAPIError.connection }
        _ = try archiveKey(archive)
        let filename = archiveFilename(post,archive:archive)
        guard let id = reserveDownload(post: post, filename: filename, encrypted: archive.props.channel.encrypted, source: .archive(kind, name, archive, post)) else { throw ChatTransferError(interfaceKey: "This attachment is already downloading, or another save location is being chosen.") }
        defer { releaseDownload(postID: post.id, id: id, epoch: expectedAccount) }
        if chosen { downloadPreferences.remember(destination: destination) }
        try await transferArchivedAttachment(kind: kind, name: name, archive: archive, post: post, to: destination, chosen: chosen, expected: expectedAccount, id: id, api: api)
        return downloadHistory.first { $0.id == id }?.destination ?? destination
    }
    private func transferArchivedAttachment(kind: ChatArchiveKind, name: String, archive: ChatArchive, post: ChatPost, to destination: URL, chosen: Bool, expected expectedAccount: Int, id: UUID, api: ChatAPIClient) async throws {
        let keyEpoch = encryptionGeneration,key = try archiveKey(archive)
        updateDownload(id, epoch: expectedAccount) { $0.beginTransfer(to: destination, size: post.file_props?.size) }
        let progress = downloadProgress(id, epoch: expectedAccount)
        let transfer = Task {
            let canonical = try await self.validatedArchiveAttachment(kind: kind, name: name, archive: archive, post: post, expected: expectedAccount,keyEpoch: keyEpoch)
            try await api.saveAttachment(postID: post.id, to: destination, replacing: chosen, decryptionKey:key, onProgress: { progress.update(received: $0, expected: $1) }, authorizeCommit: { commit in
                _ = try await self.validatedArchiveAttachment(kind: kind, name: name, archive: archive, post: post, expected: expectedAccount,keyEpoch: keyEpoch,beforeTransfer:canonical)
                try self.checkArchiveContent(archive,account:expectedAccount,keyEpoch:keyEpoch)
                guard self.downloadHistory.first(where: { $0.id == id })?.state.active == true else { throw CancellationError() }
                self.updateDownload(id, epoch: expectedAccount) { let bytes = progress.snapshot(); $0.progress(received: bytes.received, expected: bytes.expected); $0.state = .verifying }
                try await self.commitDownload(id, epoch: expectedAccount, to: destination, replacing: chosen,
                                              check: { try self.checkArchiveContent(archive,account:expectedAccount,keyEpoch:keyEpoch) }, commit: commit)
            })
        }
        downloadTasks[post.id] = (key != nil, transfer)
        do { try await withTaskCancellationHandler { try await transfer.value } onCancel: { transfer.cancel() } }
        catch { finishDownloadFailure(error, id: id, epoch: expectedAccount); throw error }
    }

    func loadArchivePosts(kind:ChatArchiveKind,name:String,archive:ChatArchive,anchor:Int64? = nil,direction:ChatArchivePageDirection = .older,threadID:Int64? = nil) async throws -> [ChatPost] {
        guard connected,let api = client else { throw ChatAPIError.connection }
        let expected = connectionGeneration,keyEpoch = encryptionGeneration
        let current = try await api.archives(kind:kind,name:name)
        try checkConversationSession(expected)
        guard let source = current.first(where:{ $0.id == archive.id }),source.isReadable,source.hasSameContentScope(as:archive) else { throw ChatAPIError.invalidResponse }
        try checkArchiveContent(source,account:expected,keyEpoch:keyEpoch)
        let posts = try await api.archivePosts(source,anchor:anchor,direction:direction,threadID:threadID)
        try checkArchiveContent(source,account:expected,keyEpoch:keyEpoch)
        return posts
    }

    func loadChannelGuests(channelID: Int64) async throws -> ChatChannelGuestsSnapshot {
        guard connected, !channelManagementBusy, let api = client else { throw ChatAPIError.connection }
        let expected = connectionGeneration
        let permissions = try await api.channelPermissions()
        try checkConversationSession(expected)
        guard permissions.allows("guest_manage") else { throw ChatTransferError(interfaceKey: "Your account cannot manage guests in this channel.") }
        let values = try await api.channels()
        try checkConversationSession(expected)
        guard Set(values.map(\.id)).count == values.count,
              let channel = values.first(where: { $0.id == channelID }), channel.supportsGuestBrowser
        else { throw ChatTransferError(interfaceKey: "Guests are available only in a joined, open private channel without encryption.") }
        let policy = try await api.guestPolicy()
        try checkConversationSession(expected)
        // Existing guests remain visible when new guest access is disabled.
        let guests = try await api.channelGuests(channelID: channelID)
        try checkConversationSession(expected)
        return .init(channel: channel, policy: policy, guests: guests, accountGeneration: expected)
    }

    func changeChannelGuest(_ change: ChatGuestChange, original: ChatChannelGuestsSnapshot) async throws -> ChatChannelGuestsSnapshot {
        guard connected, !channelManagementBusy, original.accountGeneration == accountGeneration, let api = client else { throw ChatAPIError.connection }
        let expected = accountGeneration
        return try await guestManagement.perform(change, original: original, read: { [self] in
            try await loadChannelGuests(channelID: original.channel.id)
        }, dispatch: { [self] record in
            try checkConversationSession(expected)
            guard !channelManagementBusy else { throw ChatAPIError.connection }
            try await api.applyGuestAction(record)
        }, check: { [self] in try checkConversationSession(expected) })
    }

    func loadChannelDetails(channelID:Int64) async throws -> ChatChannel {
        guard connected,!channelManagementBusy,let api = client else { throw ChatAPIError.connection }
        let expected = connectionGeneration
        do {
            let permissions = try await api.channelPermissions()
            try checkConversationSession(expected)
            let values = try await api.channels()
            try checkConversationSession(expected)
            guard Set(values.map(\.id)).count == values.count else { throw ChatAPIError.invalidResponse }
            guard let channel = values.first(where:{ $0.id == channelID }),["public","private"].contains(channel.type),channel.is_closed != true else { throw ChatTransferError(interfaceKey:"This channel is no longer available.") }
            if channelID <= 2 {
                do { _ = try await refreshAdministratorStatus() }
                catch is CancellationError { throw CancellationError() }
                catch { resetAdministratorStatus() } // Read-only details still work.
                try checkConversationSession(expected)
            }
            channelPermissions = permissions
            channels = values.sorted { title($0).localizedCaseInsensitiveCompare(title($1)) == .orderedAscending }
            unresolvedChannelDetails.remove(channelID)
            return channel
        } catch {
            guard expected == connectionGeneration,!Task.isCancelled else { throw CancellationError() };throw error
        }
    }
    @discardableResult func saveChannelDetails(original:ChatChannel,draft:ChatChannelDetailsDraft) async throws -> ChatChannel {
        let patch = try draft.patch(relativeTo:original)
        guard canEditChannelDetails(original),let api = client else { throw ChatAPIError.connection }
        let expected = connectionGeneration
        channelManagementBusy = true
        defer { if expected == connectionGeneration { channelManagementBusy = false } }
        var dispatched = false
        do {
            let permissions = try await api.channelPermissions()
            try checkConversationSession(expected)
            guard permissions.allows("channel_set") else { throw ChatTransferError(interfaceKey:"Your server permissions no longer allow changing channel details.") }
            let before = try await api.channels()
            try checkConversationSession(expected)
            guard connected,liveStatus == .live else { throw ChatTransferError(message:Self.interruptedRequest) }
            guard Set(before.map(\.id)).count == before.count,let current = before.first(where:{ $0.id == original.id }),current.hasSameDetailsScope(as: original),current.supportsDetailsEditing,pendingChannelClosures[original.id] == nil,!knownClosedChannelIDs.contains(original.id) else { throw ChatTransferError(interfaceKey:"This channel changed or is no longer available. Refresh its details before saving.") }
            guard patch.originalMatches(current,original:original) else { throw ChatChannelDetailsFailure(uncertain:false,message:NativeLocalizedStrings.text("These details changed in another client. Refresh before saving; your edits have been kept.")) }
            var administratorVerified = false
            if original.id <= 2 {
                administratorVerified = try await refreshAdministratorStatus()
                try checkConversationSession(expected)
                guard administratorVerified, isVerifiedAdministrator else { throw ChatTransferError(interfaceKey:"Administrator access is required to edit this channel. No changes were sent.") }
            }
            if !patch.isEmpty { try await Self.dispatching(&dispatched) { try await api.setNamedChannelDetails(channelID:original.id,patch:patch,administratorVerified:administratorVerified) } }
            try checkConversationSession(expected)
            let (after,confirmed) = try await ChatConfirmation.settled(after:dispatched) {
                let after = try await api.channels()
                try checkConversationSession(expected)
                guard Set(after.map(\.id)).count == after.count,let confirmed = after.first(where:{ $0.id == original.id }),confirmed.hasSameDetailsScope(as: original),confirmed.supportsDetailsEditing,patch.confirmed(by:confirmed) else { throw ChatAPIError.invalidResponse }
                return (after,confirmed)
            }
            channels = after.sorted { title($0).localizedCaseInsensitiveCompare(title($1)) == .orderedAscending }
            return confirmed
        } catch {
            guard expected == connectionGeneration else { throw CancellationError() }
            if dispatched { ChatLog.unconfirmed(error) }
            if dispatched { unresolvedChannelDetails.insert(original.id);throw ChatChannelDetailsFailure(uncertain:true,message:NativeLocalizedStrings.text("The channel update could not be confirmed. Refresh its details before trying again; your edits have been kept.")) };throw error
        }
    }
}


extension NativeChatPreviewModel {
    func canArchiveHistory(_ channel:ChatChannel) -> Bool {
        canInteract && !sending && !uploading && !uploads.isActive(in: channel.id) && !isEditingMessage && !channelManagementBusy && !conversationOrganizationBusy
            && channelActionRecoveryError == nil && channel.supportsHistoryArchiving && pendingHistoryArchives[channel.id] == nil && pendingChannelClosures[channel.id] == nil && !knownClosedChannelIDs.contains(channel.id)
            && channelPermissions?.allows("channel_archive") == true
    }
    /// Closing or archiving would take the conversation away under this work.
    private func checkNothingUnderWay(channelID:Int64) throws {
        guard !isEditingMessage else { throw ChatTransferError(interfaceKey:"Finish editing your message first, then try again.") }
        guard !uploading,!uploads.isActive(in:channelID) else { throw ChatTransferError(interfaceKey:"Wait until your files are uploaded, or stop the upload, then try again.") }
        guard !sending else { throw ChatTransferError(interfaceKey:"Another message is still being sent. Try again in a moment.") }
    }
    func prepareHistoryArchive(channelID:Int64) async throws -> ChatHistoryArchivePreparation {
        try checkNothingUnderWay(channelID:channelID)
        guard canInteract,!channelManagementBusy,let api = client,pendingHistoryArchives[channelID] == nil,pendingChannelClosures[channelID] == nil,channelActionRecoveryError == nil else { throw ChatAPIError.connection }
        let epoch = connectionGeneration
        let acl = try await api.channelPermissions();try checkConversationSession(epoch)
        guard acl.allows("channel_archive") else { throw ChatTransferError(interfaceKey:"Your server permissions do not allow archiving history.") }
        let current = try await api.channels();try checkConversationSession(epoch)
        guard Set(current.map(\.id)).count == current.count,let channel = current.first(where:{ $0.id == channelID }),channel.supportsHistoryArchiving else { throw ChatTransferError(interfaceKey:"Archiving is available for private channels you have joined.") }
        let history = try await api.posts(channelID:channelID);try checkConversationSession(epoch)
        guard Set(history.map(\.id)).count == history.count,history.allSatisfy({ $0.channel_id == channelID && $0.id > 0 }),let latest = history.map(\.id).max() else { throw ChatTransferError(interfaceKey:"There is no current history to archive.") }
        let archives = try await archivePeriodsForChannel(channel:channel,epoch:epoch)
        channelPermissions = acl
        return .init(channel:channel,latestPostID:latest,priorArchiveIDs:Set(archives.map(\.id)),accountGeneration:accountGeneration)
    }
    @discardableResult func archiveHistory(_ preparation:ChatHistoryArchivePreparation) async throws -> ChatHistoryArchived {
        guard preparation.accountGeneration == accountGeneration,canArchiveHistory(preparation.channel),let api = client else { throw ChatAPIError.connection }
        // Repeat the preflight after the confirmation dialog. A changed channel or
        // newly arrived history needs a new confirmation instead of a silent update.
        let fresh = try await prepareHistoryArchive(channelID:preparation.channel.id)
        guard fresh.channel.name == preparation.channel.name,fresh.latestPostID == preparation.latestPostID,fresh.priorArchiveIDs == preparation.priorArchiveIDs else { throw ChatTransferError(interfaceKey:"The channel or its history changed. Refresh and review before archiving.") }
        guard canArchiveHistory(fresh.channel) else { throw ChatAPIError.connection }
        let epoch = connectionGeneration
        channelManagementBusy = true
        defer { if epoch == connectionGeneration { channelManagementBusy = false } }
        let record = ChatChannelActionRecord(fresh), scope = channelActionScope
        var dispatched = false, saved = false
        do {
            try checkConversationSession(epoch)
            try rememberChannelAction(record);saved = true
            historyArchiveOutcomes[fresh.channel.id] = nil;pendingHistoryArchives[fresh.channel.id] = fresh
            try await Self.dispatching(&dispatched) { try await api.archivePrivateChannelHistory(fresh.channel) }
            try checkConversationSession(epoch)
            return try await ChatConfirmation.settled { try await confirmHistoryArchive(fresh,accepted:true,epoch:epoch) }
        } catch {
            if saved,!dispatched,forgetUndispatchedChannelAction(record,scope:scope,epoch:epoch) { pendingHistoryArchives[fresh.channel.id] = nil }
            guard epoch == connectionGeneration else { throw CancellationError() }
            if dispatched { ChatLog.unconfirmed(error) }
            if !dispatched { throw error }
            throw ChatTransferError(interfaceKey:"The archive request could not be confirmed. Use Check archive status; do not repeat the request in another client until you have checked Archive history.")
        }
    }
    func checkHistoryArchive(channelID:Int64) async throws -> ChatHistoryArchived {
        guard connected,!channelManagementBusy,let pending = pendingHistoryArchives[channelID] else { throw ChatAPIError.connection }
        let epoch = connectionGeneration
        channelManagementBusy = true
        defer { if epoch == connectionGeneration { channelManagementBusy = false } }
        return try await confirmHistoryArchive(pending,accepted:false,epoch:epoch)
    }
    /// Clears only the saved warning. Nothing is sent.
    func acknowledgeHistoryArchive(channelID:Int64) throws {
        guard connected,!channelManagementBusy,let pending = pendingHistoryArchives[channelID] else { throw ChatAPIError.connection }
        try forgetChannelAction(.init(pending));historyArchiveOutcomes[channelID] = false;pendingHistoryArchives[channelID] = nil
    }
    /// `accepted` means that the server itself said that it archived the history. Then messages that left the
    /// conversation are proof enough. Otherwise only the new archive is, because they can also have been deleted.
    private func confirmHistoryArchive(_ preparation:ChatHistoryArchivePreparation,accepted:Bool,epoch:Int) async throws -> ChatHistoryArchived {
        guard let api = client,preparation.accountGeneration == accountGeneration else { throw CancellationError() }
        let archives = try await archivePeriodsForChannel(channel:preparation.channel,epoch:epoch)
        let matches = archives.filter { !preparation.priorArchiveIDs.contains($0.id) && $0.props.channel.id == preparation.channel.id && $0.props.channel.encrypted == preparation.channel.encrypted && $0.props.reason == "user_trigger" && $0.isReadable && $0.post_id_start <= preparation.latestPostID && $0.post_id_end >= preparation.latestPostID }
        let receipt = matches.count == 1 ? matches.first : nil
        var moved = receipt != nil
        if accepted,!moved {
            let left = try await api.posts(channelID:preparation.channel.id);try checkConversationSession(epoch)
            moved = !left.contains { $0.id <= preparation.latestPostID }
        }
        guard moved else { throw ChatTransferError(interfaceKey:"No unique archive receipt is available yet. The request remains unconfirmed; check Archive history before taking further action.") }
        try forgetChannelAction(.init(kind:.archive,channelID:preparation.channel.id,channelType:preparation.channel.type,encrypted:preparation.channel.encrypted,latestPostID:preparation.latestPostID,priorArchiveIDs:preparation.priorArchiveIDs.sorted()))
        let lastID = receipt?.post_id_end ?? preparation.latestPostID
        historyArchiveOutcomes[preparation.channel.id] = true;pendingHistoryArchives[preparation.channel.id] = nil
        let cached = posts + replies + imageViewerPosts + [threadRoot,documentPreviewPost].compactMap { $0 }
        deletedPostIDs.formUnion(cached.filter { $0.channel_id == preparation.channel.id && $0.id <= lastID }.map(\.id))
        deletedPostIDs.formUnion(threadDraftChannelIDs.filter { $0.value == preparation.channel.id && $0.key <= lastID }.keys)
        retireOtherRecordings { $0.channel_id == preparation.channel.id && $0.id <= lastID }
        retireCurrentDownloads { $0.channel_id == preparation.channel.id && $0.id <= lastID }
        if selection == preparation.channel.id { closeDocumentPreview();pendingLocation = nil;threadEndedByItself = threadRoot != nil;loadSelection() }
        refreshChannels()
        return .init(archive:receipt)
    }
}


extension NativeChatPreviewModel {
    func canCloseChannel(_ channel:ChatChannel) -> Bool {
        canInteract && !sending && !uploading && !uploads.isActive(in: channel.id) && !isEditingMessage && !channelManagementBusy && !conversationOrganizationBusy
            && channelActionRecoveryError == nil && channel.supportsClosing && !knownClosedChannelIDs.contains(channel.id)
            && pendingChannelClosures[channel.id] == nil && pendingHistoryArchives[channel.id] == nil
            && channelPermissions?.allows("channel_close") == true
    }
    private func archivePeriodsForChannel(channel:ChatChannel,epoch:Int) async throws -> [ChatArchive] {
        guard let kind = channel.archiveKind,let api = client else { throw ChatAPIError.invalidResponse }
        let names = try await api.archiveNames(kind:kind);try checkConversationSession(epoch)
        var result:[ChatArchive] = []
        for name in names {
            let periods = try await api.archives(kind:kind,name:name);try checkConversationSession(epoch)
            result += periods.filter { $0.props.channel.id == channel.id }
        }
        guard Set(result.map(\.id)).count == result.count else { throw ChatAPIError.invalidResponse }
        return result
    }
    func prepareChannelClose(channelID:Int64) async throws -> ChatChannelClosePreparation {
        guard !knownClosedChannelIDs.contains(channelID) else { throw ChatTransferError(interfaceKey:"This channel is no longer joined or available for closing.") }
        try checkNothingUnderWay(channelID:channelID)
        guard canInteract,!channelManagementBusy,let api = client,
              pendingChannelClosures[channelID] == nil,pendingHistoryArchives[channelID] == nil,channelActionRecoveryError == nil else { throw ChatAPIError.connection }
        let epoch = connectionGeneration
        let acl = try await api.channelPermissions();try checkConversationSession(epoch)
        guard acl.allows("channel_close") else { throw ChatTransferError(interfaceKey:"Your server permissions do not allow closing this channel.") }
        let joined = try await api.channels();try checkConversationSession(epoch)
        let channel = try await api.channelStatus(id:channelID);try checkConversationSession(epoch)
        guard Set(joined.map(\.id)).count == joined.count,joined.contains(where:{ $0.id == channelID }),channel.supportsClosing else { throw ChatTransferError(interfaceKey:"This channel is no longer joined or available for closing.") }
        let periods = try await archivePeriodsForChannel(channel:channel,epoch:epoch)
        channelPermissions = acl
        return .init(channel:channel,priorArchiveIDs:Set(periods.map(\.id)),accountGeneration:accountGeneration)
    }
    @discardableResult func closeChannel(_ preparation:ChatChannelClosePreparation) async throws -> ChatChannelClosed {
        guard preparation.accountGeneration == accountGeneration,canCloseChannel(preparation.channel),let api = client else { throw ChatAPIError.connection }
        let fresh = try await prepareChannelClose(channelID:preparation.channel.id)
        guard fresh.channel.name == preparation.channel.name,fresh.channel.type == preparation.channel.type,fresh.channel.encrypted == preparation.channel.encrypted,
              fresh.channel.total_member_count == preparation.channel.total_member_count,fresh.priorArchiveIDs == preparation.priorArchiveIDs else { throw ChatTransferError(interfaceKey:"The channel changed. Refresh and review its details before closing.") }
        guard canCloseChannel(fresh.channel) else { throw ChatAPIError.connection }
        let epoch = connectionGeneration
        channelManagementBusy = true
        defer { if epoch == connectionGeneration { channelManagementBusy = false } }
        let record = ChatChannelActionRecord(fresh), scope = channelActionScope
        var dispatched = false, saved = false
        do {
            try checkConversationSession(epoch)
            try rememberChannelAction(record);saved = true
            pendingChannelClosures[fresh.channel.id] = fresh
            try await Self.dispatching(&dispatched) { try await api.closeChatChannel(fresh.channel) }
            try checkConversationSession(epoch)
            return try await confirmChannelClose(fresh,accepted:true,epoch:epoch)
        } catch {
            if saved,!dispatched,forgetUndispatchedChannelAction(record,scope:scope,epoch:epoch) { pendingChannelClosures[fresh.channel.id] = nil }
            guard epoch == connectionGeneration else { throw CancellationError() }
            if dispatched { ChatLog.unconfirmed(error) }
            if !dispatched { throw error }
            throw ChatTransferError(interfaceKey:"Closing could not be confirmed. Use Check close status; do not repeat this request. Check the conversation list and Archive history before taking further action.")
        }
    }
    func checkChannelClose(channelID:Int64) async throws -> ChatChannelClosed {
        guard connected,!channelManagementBusy,let pending = pendingChannelClosures[channelID] else { throw ChatAPIError.connection }
        let epoch = connectionGeneration;channelManagementBusy = true
        defer { if epoch == connectionGeneration { channelManagementBusy = false } }
        // The server announces every closing, so its event is as good as the answer that was lost.
        return try await confirmChannelClose(pending,accepted:knownClosedChannelIDs.contains(channelID),epoch:epoch)
    }
    /// Clears only the saved warning. Nothing is sent.
    func acknowledgeChannelClose(channelID:Int64) throws {
        guard connected,!channelManagementBusy,let pending = pendingChannelClosures[channelID] else { throw ChatAPIError.connection }
        try forgetChannelAction(.init(pending));pendingChannelClosures[channelID] = nil
    }
    /// `accepted` means that the server itself said that it closed the channel. Without that, leaving the list proves
    /// nothing, because a removed member no longer sees the channel either. Then only the new archive does.
    private func confirmChannelClose(_ preparation:ChatChannelClosePreparation,accepted:Bool,epoch:Int) async throws -> ChatChannelClosed {
        guard let api = client,preparation.accountGeneration == accountGeneration else { throw CancellationError() }
        var listed = true
        for delay in accepted ? ChatConfirmation.delays : [0] where listed {
            if delay > 0 { try await Task.sleep(nanoseconds:UInt64(delay * 1_000_000_000));try checkConversationSession(epoch) }
            let joined = try await api.channels();try checkConversationSession(epoch)
            listed = Set(joined.map(\.id)).count != joined.count || joined.contains { $0.id == preparation.channel.id }
        }
        guard !listed else { throw ChatTransferError(interfaceKey:"The channel is still listed. Closing remains unconfirmed; check its status again.") }
        var periods:[ChatArchive] = []
        do { periods = try await archivePeriodsForChannel(channel:preparation.channel,epoch:epoch) }
        catch { try checkConversationSession(epoch);try Task.checkCancellation();guard accepted else { throw error } }
        let matches = periods.filter { !preparation.priorArchiveIDs.contains($0.id) && $0.props.reason == "channel_closed" && $0.props.channel.type == preparation.channel.type && $0.props.channel.encrypted == preparation.channel.encrypted }
        let receipt = matches.count == 1 ? matches.first : nil
        guard accepted || receipt != nil else { throw ChatTransferError(interfaceKey:"The channel is no longer listed, but no unique closed-channel archive is available. Closing remains unconfirmed; check Archive history.") }
        try forgetChannelAction(.init(kind:.close,channelID:preparation.channel.id,channelType:preparation.channel.type,encrypted:preparation.channel.encrypted,latestPostID:nil,priorArchiveIDs:preparation.priorArchiveIDs.sorted()))
        pendingChannelClosures[preparation.channel.id] = nil
        invalidateClosedChannel(preparation.channel.id)
        return .init(archive:receipt)
    }
    private func invalidateClosedChannel(_ id:Int64,byApp:Bool = false) {
        rememberTitlesOfUnsentText()
        knownClosedChannelIDs.insert(id)
        memberReadIDs[id] = nil
        channelMemberIDs[id] = nil
        channelNames[id] = nil
        channels.removeAll { $0.id == id }
        if selection == id {
            closeDocumentPreview();pendingLocation = nil;leaveSelectedConversation(toPrevious: !byApp, byApp: byApp)
            if byApp { showNotice(.init(kind: .conversation, text: NativeLocalizedStrings.text("This conversation is no longer available."))) }
        } else {
            if documentPreviewPost?.channel_id == id { closeDocumentPreview() }
            if imageViewerPost?.channel_id == id { closeImageViewer() }
            if threadRoot?.channel_id == id { closeThread() }
        }
    }
}

// MARK: Where the reader goes when a conversation opens or ends by itself
extension NativeChatPreviewModel {
    private func noteConversationChange(from previous: Int64?) {
        bulkReloadChannelID = nil
        guard connected else { return }
        visits.move(from: previous, to: selection)
        if let previous { previousConversationID = previous }
        if let selection, let draftIdentity { lastConversations?.remember(selection, scope: draftIdentity) }
    }

    /// Opening a hidden conversation would show it again, so it is never a place to return to.
    func canReturn(to id: Int64) -> Bool {
        channels.contains { $0.id == id && $0.is_joined != false && $0.is_closed != true && !knownClosedChannelIDs.contains(id)
            && !$0.hiddenFromSidebar(selectedID: nil, notifyType: serverPolicy.notifyType) && !($0.type == "chatbot" && blockedBotIDs.contains($0.creator_id ?? 0)) }
    }
    private var personalSpaceID: Int64? {
        channels.first { $0.type == "synobot" && $0.is_joined != false && $0.is_closed != true }?.id
    }

    /// A notification, a link or the person's own choice always wins.
    private func openLastConversation(whileNotificationWaits: Bool = false) {
        guard let lastConversations, let draftIdentity, selection == nil,
              pendingLocation == nil, whileNotificationWaits || notificationRouting.pending == nil else { return }
        let last = lastConversations.channelID(scope: draftIdentity).flatMap { canReturn(to: $0) ? $0 : nil }
        guard let id = last ?? personalSpaceID else { return }
        selection = id
        loadSelection()
        // A draft shown again was not typed after the click.
        if textAtWaitingClick != nil { textAtWaitingClick = composerText }
    }

    /// Closing or hiding returns to the conversation before it; losing access returns to the private space.
    private func leaveSelectedConversation(toPrevious: Bool = false, byApp: Bool = false) {
        let previous = toPrevious ? previousConversationID.flatMap { $0 != selection && canReturn(to: $0) ? $0 : nil } : nil
        // A waiting notification chooses the next conversation itself.
        selection = !notificationOpensNext ? previous ?? personalSpaceID.flatMap { $0 == selection ? nil : $0 } : nil
        if byApp { movedByApp = true }
        loadSelection()
    }

    /// An unsaved edit or a send in progress finishes first.
    private func leaveGloballyHiddenConversation() {
        guard let channel = selectedChannel, channel.isGloballyHidden, !isEditingMessage, !sending else { return }
        let name = title(channel)
        leaveSelectedConversation(byApp: true)
        showNotice(.init(kind: .conversation, text: NativeLocalizedStrings.object("The administrator has hidden %@.", name)))
    }

    private func resumeDeferredConversationChanges() {
        guard connected, !isEditingMessage else { return }
        if let id = bulkReloadChannelID, id == selection { replaceOpenHistory() }
        leaveGloballyHiddenConversation()
    }

    /// The event names whole conversations, not messages, so rows cannot be removed one by one.
    private func reloadAfterBulkDeletion(in ids: Set<Int64>) {
        guard !ids.isEmpty else { return }
        latestReplyCache.clear()
        ids.forEach(forgetRecentPage)
        searchMemory.markStale()
        if imageViewerPosts.contains(where: { ids.contains($0.channel_id) }) { closeImageViewer() }
        if let post = documentPreviewPost, ids.contains(post.channel_id) { closeDocumentPreview() }
        if let id = selection, ids.contains(id) {
            if isEditingMessage { bulkReloadChannelID = id }
            else { replaceOpenHistory() }
        }
        collectionResyncs.send(connectionGeneration)
    }

    private func replaceOpenHistory() {
        bulkReloadChannelID = nil
        // A message still being opened stays the target. One already on screen gives way to the newest history.
        if pendingLocation == nil, let request = currentContextRequest, !messageContextUnavailable,
           request.status == .pending || (loadingThread && request.location.thread != nil && request.location.thread == threadRoot?.id) {
            pendingLocation = request.location
        }
        closeDocumentPreview()
        if threadRoot != nil {
            // Keep the thread and its draft open, but load its replies again from nothing.
            replies = []
            threadViewport = nil; threadRecoveryAnchor = nil; requestedThreadReplyID = nil; earliestLoadedReplyID = nil
            threadViewingContext = false; canLoadOlderReplies = false; canLoadNewerReplies = false
            threadIncomplete = true; threadRefreshBoundary = nil
        }
        loadSelection(preservingThread: true)
    }
}

// MARK: Account and connection changes made on the server
extension NativeChatPreviewModel {
    /// Match the sign-in name first. Only an unknown name asks the server, because that call can change the account.
    private func identifyAccount(named username: String, among listed: [ChatUser], using api: ChatAPIClient, checkCurrent: () throws -> Void) async throws
        -> (users: [ChatUser], id: Int64?, refusal: String?) {
        var users = listed
        if let id = users.first(where: { $0.username?.caseInsensitiveCompare(username) == .orderedSame })?.user_id { return (users, id, nil) }
        do {
            let id = try await api.chatLoginUserID()
            try checkCurrent()
            if !users.contains(where: { $0.user_id == id }) {
                users = try await api.users()
                try checkCurrent()
            }
            return (users, id, nil)
        } catch {
            try checkCurrent()
            guard case ChatAPIError.server(let code) = error, ChatAPIError.serverReasons[code] != nil else { return (users, nil, nil) }
            return (users, nil, error.localizedDescription)
        }
    }

    /// The person did not choose this, so the saved drafts of this account stay on this Mac.
    private func endAccountAccess(_ reason: String) {
        flushRecoverableDrafts(); draftStore?.deactivate()
        signOutLocally()
        showNotice(.init(kind: .access, text: reason))
    }
    private func endGuestAccess() {
        endAccountAccess(NativeLocalizedStrings.text("The administrator has turned off guest access. Contact the administrator if you need to sign in again."))
    }

    /// Changes made in this window lock first, so only a change made elsewhere is explained.
    private func explainKeyChange(from old: ChatEncryptionKeyPair?, to new: ChatEncryptionKeyPair?) {
        guard encryptionUnlocked else { return }
        let key = old?.public_key == new?.public_key
            ? "Your encryption password was changed on another device. Unlock again with the new password."
            : "Your encryption keys were replaced on another device. Unlock again to read encrypted conversations."
        let returns = hasUnsentEncryptedText ? " " + NativeLocalizedStrings.text("Your unsent text comes back after you unlock.") : ""
        showNotice(.init(kind: .encryptionKey, text: NativeLocalizedStrings.text(key) + returns))
    }

    private func showBotFailure(_ payload: ChatJSON) {
        // Zero means the conversation that is open now. Other kinds have no known meaning.
        guard connected, payload["type"]?.string == "outgoing_fail", let channelID = payload["channel_id"]?.integer,
              let selection, channelID == 0 || channelID == selection else { return }
        let bot = payload["bot_id"]?.integer.flatMap { id in directory.first { $0.user_id == id } }.map(displayName)
            ?? NativeLocalizedStrings.text("The bot")
        showNotice(.init(kind: .bot, text: NativeLocalizedStrings.object("%@ did not receive the message because its server did not respond. Contact the bot’s owner.", bot),
                         channelID: selection))
    }

    private func liveConnectionRefused(_ code: Int?, version: String) {
        guard let code else { return }
        if code == 504 { endGuestAccess(); return }
        if ChatAPIError.server(code).isExpiredSession { refusedAccount = account }
        // These pass by themselves, so a new sign-in would not help.
        let passes = [414, 416, 603].contains(code)
        let known = ChatAPIError.serverReasons[code] != nil || code == 105
        if !passes || explainedBusyCode != code { showNotice(.init(kind: .connection, text: known ? ChatAPIError.server(code).message()
            : NativeLocalizedStrings.integer("The sign-in session was rejected (%lld). Sign in to Synology Chat again and reconnect.", Int64(code)),
            offersSignIn: code != 505 && !passes)) }
        explainedBusyCode = passes ? code : nil
        if passes { live = nil; liveStatus = .offline; retryLiveStart(expected: connectionGeneration, after: Self.busyServerRetryDelay) }
        if code == 505 { resumeAfterServerUpdate(from: version) }
    }

    /// Try each client version once, so a server that keeps refusing cannot cause a loop.
    private func resumeAfterServerUpdate(from version: String) {
        refusedLiveVersions.insert(version)
        guard let api = client, account != nil, let refused = live else { return }
        let expected = connectionGeneration, key = UUID()
        eventTasks[key] = Task { [weak self] in
            defer { self?.eventTasks[key] = nil }
            let current = try? await api.runtimeVersion()
            guard let self, let current, !Task.isCancelled, self.connectionGeneration == expected, self.connected,
                  self.live === refused, self.liveStatus == .rejected, !self.refusedLiveVersions.contains(current), let session = self.account?.session else { return }
            self.live = nil
            self.startLiveConnection(session: session, version: current, expected: expected)
        }
    }

    private func refreshChannelPermissionsInBackground() {
        guard let api = client else { return }
        let expected = connectionGeneration, key = UUID()
        eventTasks[key] = Task { [weak self] in
            defer { self?.eventTasks[key] = nil }
            // A failed read keeps the last known permissions; each action checks again on the server.
            guard let permissions = try? await api.channelPermissions(), let self, !Task.isCancelled,
                  self.connectionGeneration == expected else { return }
            self.channelPermissions = permissions
        }
    }
}


extension NativeChatPreviewModel {
    /// Called only after a coherent, authenticated account snapshot is available.
    var canRetryChannelActionRecovery:Bool { connected && !channelManagementBusy && channelActionScope != nil }
    func retryChannelActionRecovery() {
        guard canRetryChannelActionRecovery,let scope = channelActionScope else { return }
        restoreChannelActions(scope:scope,loaded:channels)
    }
    func restoreChannelActions(scope:String,loaded:[ChatChannel]) {
        channelActionScope = scope
        pendingHistoryArchives = [:];pendingChannelClosures = [:]
        do {
            let records = try channelActionJournal.activate(scope:scope)
            var archives:[Int64:ChatHistoryArchivePreparation] = [:],closures:[Int64:ChatChannelClosePreparation] = [:]
            for record in records {
                let channel = try record.channel(loaded:loaded)
                switch record.kind {
                case .archive: archives[channel.id] = .init(channel:channel,latestPostID:record.latestPostID!,priorArchiveIDs:Set(record.priorArchiveIDs),accountGeneration:accountGeneration)
                case .close: closures[channel.id] = .init(channel:channel,priorArchiveIDs:Set(record.priorArchiveIDs),accountGeneration:accountGeneration)
                }
            }
            pendingHistoryArchives = archives;pendingChannelClosures = closures;channelActionRecoveryError = nil
        } catch {
            channelActionRecoveryError = NativeLocalizedStrings.text("Could not read pending channel actions. Archiving and closing are disabled; the saved record has been preserved.")
        }
    }
    private func rememberChannelAction(_ record:ChatChannelActionRecord) throws {
        do { try channelActionJournal.remember(record) }
        catch { channelActionRecoveryError = NativeLocalizedStrings.text("Could not save the pending channel action. No request was sent. Archiving and closing are disabled.");throw ChatTransferError(message:channelActionRecoveryError!) }
    }
    /// Removes the record of a request that changed nothing. False when it stays for the current account.
    private func forgetUndispatchedChannelAction(_ record:ChatChannelActionRecord,scope:String?,epoch:Int) -> Bool {
        do { try channelActionJournal.removeUndispatched(record,originalScope:scope);return epoch == connectionGeneration } catch { return false }
    }
    private func forgetChannelAction(_ record:ChatChannelActionRecord) throws {
        do { try channelActionJournal.remove(record);channelActionRecoveryError = nil }
        catch { channelActionRecoveryError = NativeLocalizedStrings.text("The server result was confirmed, but its local recovery record could not be updated. Check status again after local storage is available.");throw ChatTransferError(message:channelActionRecoveryError!) }
    }
}


extension NativeChatPreviewModel {
    /// Settings that are closed and opened again can still be saving the last change. That is a reason to wait, not an error.
    private func waitWhile(_ busy: @autoclosure () -> Bool) async throws {
        let epoch = connectionGeneration
        for _ in 0..<400 where connected && epoch == connectionGeneration && busy() { try await Task.sleep(nanoseconds: 50_000_000) }
    }
    /// What a settings screen calls when a change fails after the screen was closed.
    func unsavedSettingNotice() -> (String) -> Void {
        let epoch = accountGeneration
        return { [weak self] reason in
            guard let self, self.accountGeneration == epoch else { return }
            self.error = NativeLocalizedStrings.object("A change in Settings was not saved. %@", reason)
        }
    }
    func loadNotificationSettings() async throws -> ChatNotificationSettingsSnapshot {
        try await waitWhile(notificationPreferencesBusy)
        guard connected,!notificationPreferencesBusy,let api = client else { throw ChatAPIError.connection }
        let epoch = connectionGeneration
        notificationPreferencesBusy = true
        defer { if epoch == connectionGeneration { notificationPreferencesBusy = false } }
        let settings = try await api.notificationSettings();try checkConversationSession(epoch)
        let clock = try await api.serverClock();try checkConversationSession(epoch)
        notificationPreferencesNeedRefresh = false
        let snapshot = ChatNotificationSettingsSnapshot(settings:settings,clock:clock,timeZone:directory.first(where:{ $0.user_id == currentUserID })?.profileTimeZone,accountGeneration:accountGeneration)
        snooze.update(snapshot);return snapshot
    }
    /// A background read of the pause state. Unlike loading the settings, it does
    /// not settle an earlier change that still needs checking.
    func readSnoozePreferences() async throws -> (preferences:ChatNotificationPreferences,clock:ChatServerClock,timeZone:TimeZone?) {
        guard connected,let api = client else { throw ChatAPIError.connection }
        let epoch = connectionGeneration
        let preferences = try await api.notificationPreferences();try checkConversationSession(epoch)
        let clock = preferences.hasSnoozeConfiguration ? try await api.serverClock() : ChatServerClock(offset:0);try checkConversationSession(epoch)
        return (preferences,clock,directory.first(where:{ $0.user_id == currentUserID })?.profileTimeZone)
    }
    func saveNotificationSettings(original:ChatNotificationSettingsSnapshot,draft:ChatNotificationSettingsDraft) async throws -> ChatNotificationSettingsSnapshot {
        let patch = try draft.patch(from:original.settings)
        guard !patch.isEmpty else { throw ChatAPIError.invalidResponse }
        var conflictKeys = Set(patch.keys)
        if patch["snooze_schedule_enable"] != nil {
            guard original.timeZone == directory.first(where:{ $0.user_id == currentUserID })?.profileTimeZone else { throw ChatPreferenceUpdateFailure(uncertain:false,message:NativeLocalizedStrings.text("Your account time zone changed. Refresh before saving this schedule.")) }
            conflictKeys.formUnion(["snooze_schedule_enable","snooze_schedule_start","snooze_schedule_end"])
        }
        return try await updateNotificationSettings(original:original,conflictKeys:conflictKeys) { _ in patch }
    }
    func setNotificationSnooze(minutes:Int,original:ChatNotificationSettingsSnapshot) async throws -> ChatNotificationSettingsSnapshot {
        guard [0,20,60,120,240,480,1440].contains(minutes) else { throw ChatAPIError.invalidResponse }
        return try await updateNotificationSettings(original:original,conflictKeys:["snooze"]) { clock in
            ["snooze":.integer(minutes == 0 ? 0 : clock.milliseconds()+Int64(minutes)*60_000)]
        }
    }
    private func updateNotificationSettings(original:ChatNotificationSettingsSnapshot,conflictKeys:Set<String>,patch:(ChatServerClock)->[String:ChatParameter]) async throws -> ChatNotificationSettingsSnapshot {
        guard connected,!notificationPreferencesBusy,!notificationPreferencesNeedRefresh,original.accountGeneration == accountGeneration,let api = client else { throw ChatAPIError.connection }
        let epoch = connectionGeneration;notificationPreferencesBusy = true
        defer { if epoch == connectionGeneration { notificationPreferencesBusy = false } }
        var dispatched = false
        do {
            let current = try await api.notificationSettings();try checkConversationSession(epoch)
            guard current.matches(original.settings,keys:conflictKeys) else { throw ChatPreferenceUpdateFailure(uncertain:false,message:NativeLocalizedStrings.text("These preferences changed in another client. Refresh before saving.")) }
            let clock = try await api.serverClock();try checkConversationSession(epoch)
            let values = patch(clock)
            try await Self.dispatching(&dispatched) { try await api.setNotificationSettings(values) };try checkConversationSession(epoch)
            let after = try await ChatConfirmation.settled(after:dispatched) {
                let after = try await api.notificationSettings();try checkConversationSession(epoch)
                guard values.allSatisfy({ key,value in (try? JSONEncoder().encode(after.fields[key])) == (try? JSONEncoder().encode(Optional(value))) }) else { throw ChatAPIError.invalidResponse }
                return after
            }
            let snapshot = ChatNotificationSettingsSnapshot(settings:after,clock:clock,timeZone:original.timeZone,accountGeneration:accountGeneration)
            snooze.update(snapshot);return snapshot
        } catch {
            guard epoch == connectionGeneration else { throw CancellationError() }
            if dispatched { ChatLog.unconfirmed(error) }
            if dispatched { notificationPreferencesNeedRefresh = true;throw ChatPreferenceUpdateFailure(uncertain:true,message:NativeLocalizedStrings.text("The preference change could not be confirmed. Refresh to check the server before trying again.")) }
            throw error
        }
    }
}


extension NativeChatPreviewModel {
    func loadManualPresence() async throws -> ChatManualPresenceSnapshot {
        try await waitWhile(manualPresenceBusy)
        guard connected,!manualPresenceBusy,currentUserID != nil else { throw ChatAPIError.connection }
        let epoch = connectionGeneration;manualPresenceBusy = true
        defer { if epoch == connectionGeneration { manualPresenceBusy = false } }
        try await confirmUserProfiles();try checkConversationSession(epoch)
        guard let userID = currentUserID,let away = manualAway else { throw ChatTransferError(interfaceKey:"This server did not provide your manual availability setting.") }
        manualPresenceNeedsRefresh = false
        return .init(userID:userID,away:away,accountGeneration:accountGeneration)
    }
    func setManualPresence(away:Bool,original:ChatManualPresenceSnapshot) async throws -> ChatManualPresenceSnapshot {
        guard connected,!manualPresenceBusy,!manualPresenceNeedsRefresh,original.accountGeneration == accountGeneration,original.userID == currentUserID,let api = client else { throw ChatAPIError.connection }
        let epoch = connectionGeneration;manualPresenceBusy = true
        defer { if epoch == connectionGeneration { manualPresenceBusy = false } }
        var dispatched = false
        do {
            try await confirmUserProfiles();try checkConversationSession(epoch)
            guard let current = manualAway else { throw ChatTransferError(interfaceKey:"Manual availability is unavailable. Refresh before trying again.") }
            guard current == original.away else { throw ChatManualPresenceFailure(uncertain:false,message:NativeLocalizedStrings.text("Your availability changed in another client. Refresh before changing it.")) }
            if current != away {
                try await Self.dispatching(&dispatched) { try await api.setManualAway(away) };try checkConversationSession(epoch)
                try await ChatConfirmation.settled(after:dispatched) {
                    try await confirmUserProfiles();try checkConversationSession(epoch)
                    guard manualAway == away else { throw ChatAPIError.invalidResponse }
                }
            }
            return .init(userID:original.userID,away:away,accountGeneration:accountGeneration)
        } catch {
            guard epoch == connectionGeneration else { throw CancellationError() }
            if dispatched { ChatLog.unconfirmed(error) }
            if dispatched { manualPresenceNeedsRefresh = true;throw ChatManualPresenceFailure(uncertain:true,message:NativeLocalizedStrings.text("Your availability change could not be confirmed. Refresh to check the server before trying again.")) }
            throw error
        }
    }
}


extension NativeChatPreviewModel {
    private func profileEditSnapshot(policy:ChatProfileEditingPolicy) throws -> ChatProfileEditSnapshot {
        guard let id = currentUserID,let user = directory.first(where:{ $0.user_id == id }),let description = user.user_props?.description else { throw ChatTransferError(interfaceKey:"Your editable profile could not be loaded from this server.") }
        return .init(userID:id,nickname:user.nickname,description:description,policy:policy,accountGeneration:accountGeneration,avatarVersion:user.avatar_version,email:user.user_props?.email ?? "")
    }
    func loadEditableProfile() async throws -> ChatProfileEditSnapshot {
        guard connected,!profileEditingBusy,let api = client else { throw ChatAPIError.connection }
        let epoch = connectionGeneration;profileEditingBusy = true
        defer { if epoch == connectionGeneration { profileEditingBusy = false } }
        let policy = try await api.profileEditingPolicy();try checkConversationSession(epoch)
        try await confirmUserProfiles();try checkConversationSession(epoch)
        let snapshot = try profileEditSnapshot(policy:policy);profileEditingNeedsRefresh = false;return snapshot
    }
    func saveProfileText(_ draft:ChatProfileTextDraft,original:ChatProfileEditSnapshot) async throws -> ChatProfileEditSnapshot {
        guard connected,!profileEditingBusy,!profileEditingNeedsRefresh,original.accountGeneration == accountGeneration,original.userID == currentUserID,let api = client else { throw ChatAPIError.connection }
        let patch = try draft.patch(from:original),epoch = connectionGeneration;profileEditingBusy = true
        defer { if epoch == connectionGeneration { profileEditingBusy = false } }
        var dispatched = false
        do {
            let policy = try await api.profileEditingPolicy();try checkConversationSession(epoch)
            try await confirmUserProfiles();try checkConversationSession(epoch)
            let fresh = try profileEditSnapshot(policy:policy)
            for field in patch.keys {
                guard policy.allows(field) else { throw ChatProfileEditFailure(uncertain:false,message:NativeLocalizedStrings.text("Your administrator now manages this field. Refresh your profile.")) }
                guard fresh.text(field) == original.text(field) else { throw ChatProfileEditFailure(uncertain:false,message:NativeLocalizedStrings.text("Your profile changed in another client. Refresh before saving.")) }
            }
            if !patch.isEmpty {
                try await Self.dispatching(&dispatched) { try await api.setProfileText(patch) };try checkConversationSession(epoch)
            }
            return try await ChatConfirmation.settled(after:dispatched) {
                if dispatched { try await confirmUserProfiles();try checkConversationSession(epoch) }
                let result = try profileEditSnapshot(policy:policy)
                for (field,value) in patch {
                    guard case .string(let desired) = value,result.text(field) == desired else { throw ChatAPIError.invalidResponse }
                }
                return result
            }
        } catch {
            guard epoch == connectionGeneration else { throw CancellationError() }
            if dispatched { ChatLog.unconfirmed(error) }
            if dispatched { profileEditingNeedsRefresh = true;throw ChatProfileEditFailure(uncertain:true,message:NativeLocalizedStrings.text("Your profile change could not be confirmed. Refresh to check the server before trying again.")) }
            throw error
        }
    }
}

extension NativeChatPreviewModel {
    func loadEditableProfilePhoto() async throws -> ChatProfilePhotoSnapshot {
        let epoch = accountGeneration,requiredRefresh = profileEditingNeedsRefresh
        do {
        let profile = try await loadEditableProfile();try checkConversationSession(epoch)
        guard let version = profile.avatarVersion,version >= 0,let api = client,!profileEditingBusy else { throw ChatTransferError(interfaceKey:"Your profile photo information is unavailable.") }
        profileEditingBusy = true
        defer { if epoch == accountGeneration { profileEditingBusy = false } }
        let data = version > 0 ? try await api.avatarData(userID:profile.userID,size:.large,version:version) : nil
        try checkConversationSession(epoch)
        if let data,NativeAvatarStore.decode(data,maximumPixelSize:512) == nil { throw ChatAPIError.invalidResponse }
        return .init(profile:profile,image:data)
        } catch {
            if epoch == accountGeneration,requiredRefresh { profileEditingNeedsRefresh = true }
            throw error
        }
    }
    func saveProfilePhoto(_ png:Data?,original:ChatProfileEditSnapshot) async throws -> ChatProfilePhotoSnapshot {
        guard connected,!profileEditingBusy,!profileEditingNeedsRefresh,original.accountGeneration == accountGeneration,original.userID == currentUserID,original.avatarVersion != nil,let api = client else { throw ChatAPIError.connection }
        if let png { guard let image = NativeAvatarStore.decode(png,maximumPixelSize:512),image.size.width == 256,image.size.height == 256 else { throw ChatAPIError.invalidResponse } }
        let epoch = accountGeneration;profileEditingBusy = true
        defer { if epoch == accountGeneration { profileEditingBusy = false } }
        var dispatched = false
        do {
            let policy = try await api.profileEditingPolicy();try checkConversationSession(epoch)
            guard policy.allows("avatar") else { throw ChatTransferError(interfaceKey:"Your administrator manages your profile photo.") }
            try await confirmUserProfiles();try checkConversationSession(epoch)
            let fresh = try profileEditSnapshot(policy:policy)
            guard fresh.avatarVersion == original.avatarVersion else { throw ChatProfileEditFailure(uncertain:false,message:NativeLocalizedStrings.text("Your profile photo changed in another client. Refresh before changing it.")) }
            if png != nil || fresh.avatarVersion != 0 {
                try await Self.dispatching(&dispatched) { if let png { try await api.uploadProfilePhoto(png) } else { try await api.removeProfilePhoto() } }
                try checkConversationSession(epoch)
            }
            return try await ChatConfirmation.settled(after:dispatched) {
                if dispatched { try await confirmUserProfiles();try checkConversationSession(epoch) }
                let result = try profileEditSnapshot(policy:policy)
                guard let version = result.avatarVersion,png == nil ? version == 0 : version > 0 && version != original.avatarVersion else { throw ChatAPIError.invalidResponse }
                let canonical = version > 0 ? try await api.avatarData(userID:result.userID,size:.large,version:version) : nil
                try checkConversationSession(epoch)
                if let canonical,NativeAvatarStore.decode(canonical,maximumPixelSize:512) == nil { throw ChatAPIError.invalidResponse }
                return ChatProfilePhotoSnapshot(profile:result,image:canonical)
            }
        } catch {
            guard epoch == accountGeneration else { throw CancellationError() }
            if dispatched { ChatLog.unconfirmed(error) }
            if dispatched { profileEditingNeedsRefresh = true;throw ChatProfileEditFailure(uncertain:true,message:NativeLocalizedStrings.text("Your profile photo change could not be confirmed. Refresh to see the server photo before trying again.")) }
            throw error
        }
    }
}


extension NativeChatPreviewModel {
    func loadPairedDevices() async throws -> ChatPairedDevicesSnapshot {
        guard connected,!pairedDevicesBusy,let api = client else { throw ChatAPIError.connection }
        let epoch = accountGeneration;pairedDevicesBusy = true
        defer { if epoch == accountGeneration { pairedDevicesBusy = false } }
        let devices = try await api.pairedNotificationDevices();try checkConversationSession(epoch)
        pairedDevicesNeedRefresh = false;return .init(devices:devices,accountGeneration:epoch)
    }
    func unpairDevice(_ device:ChatPairedDevice,original:ChatPairedDevicesSnapshot) async throws -> ChatPairedDevicesSnapshot {
        guard connected,!pairedDevicesBusy,!pairedDevicesNeedRefresh,original.accountGeneration == accountGeneration,original.devices.contains(device),let api = client else { throw ChatAPIError.connection }
        let epoch = accountGeneration;pairedDevicesBusy = true
        defer { if epoch == accountGeneration { pairedDevicesBusy = false } }
        var dispatched = false
        do {
            let current = try await api.pairedNotificationDevices();try checkConversationSession(epoch)
            if let fresh = current.first(where:{ $0.id == device.id }) {
                guard fresh == device else { throw ChatDeviceUpdateFailure(uncertain:false,message:NativeLocalizedStrings.text("This device changed since you opened the list. Refresh before unpairing it.")) }
                try await Self.dispatching(&dispatched) { try await api.unpairNotificationDevice(fresh) };try checkConversationSession(epoch)
                let result = try await ChatConfirmation.settled(after:dispatched) {
                    let result = try await api.pairedNotificationDevices();try checkConversationSession(epoch)
                    guard !result.contains(where:{ $0.id == device.id }) else { throw ChatAPIError.invalidResponse }
                    return result
                }
                return .init(devices:result,accountGeneration:epoch)
            }
            return .init(devices:current,accountGeneration:epoch)
        } catch {
            guard epoch == accountGeneration else { throw CancellationError() }
            if dispatched { ChatLog.unconfirmed(error) }
            if dispatched { pairedDevicesNeedRefresh = true;throw ChatDeviceUpdateFailure(uncertain:true,message:NativeLocalizedStrings.text("Unpairing could not be confirmed. Refresh the device list before trying again.")) }
            throw error
        }
    }
}


extension NativeChatPreviewModel {
    func archivePeriodPresentation(_ archive:ChatArchive) -> ChatArchivePeriodPresentation {
        .init(archive:archive,regional:regionalDisplay)
    }
    func formattedDate(_ date: Date, dateOnly: Bool = false, timeOnly: Bool = false, includingSeconds: Bool = false, zone: TimeZone = .current) -> String {
        if let regionalDisplay {
            return regionalDisplay.format(date, dateOnly: dateOnly, timeOnly: timeOnly, zone: zone, precision: includingSeconds ? .seconds : .minutes)
        }
        var style = Date.FormatStyle(date: timeOnly ? .omitted : .abbreviated, time: dateOnly ? .omitted : (includingSeconds ? .standard : .shortened))
        style.timeZone = zone
        return date.formatted(style)
    }
    private func readRegionalSettings(_ api:ChatAPIClient,epoch:Int) async throws -> ChatRegionalSnapshot {
        let personal = try await api.desktopPersonalSettings();try checkConversationSession(epoch)
        let defaults = try await api.regionalDefaults();try checkConversationSession(epoch)
        let zones = try await api.regionalTimeZones();try checkConversationSession(epoch)
        let policy = try await api.profileEditingPolicy();try checkConversationSession(epoch)
        try await confirmUserProfiles()
        try checkConversationSession(epoch)
        guard let id = currentUserID,let timezone = directory.first(where:{$0.user_id == id})?.user_props?.timezone else { throw ChatAPIError.invalidResponse }
        return .init(personal:personal,defaults:defaults,zones:zones,userID:id,timezone:timezone,policy:policy,accountGeneration:epoch)
    }
    /// The date and time format can be changed on another device.
    private func refreshRegionalDisplayInBackground() {
        guard connected,!regionalSettingsBusy,let api = client else { return }
        let epoch = accountGeneration,key = UUID(),known = regionalDisplay
        eventTasks[key] = Task { [weak self] in
            defer { self?.eventTasks[key] = nil }
            // A settings page opened meanwhile has read or saved something newer.
            guard let display = try? await api.regionalDisplay(),let self,!Task.isCancelled,self.accountGeneration == epoch,
                  !self.regionalSettingsBusy,self.regionalDisplay == known,display != known else { return }
            self.regionalDisplay = display
        }
    }
    func loadRegionalSettings() async throws -> ChatRegionalSnapshot {
        try await waitWhile(regionalSettingsBusy)
        guard connected,!regionalSettingsBusy,let api = client else { throw ChatAPIError.connection }
        let epoch = accountGeneration;regionalSettingsBusy = true
        defer { if epoch == accountGeneration { regionalSettingsBusy = false } }
        let result = try await readRegionalSettings(api,epoch:epoch);regionalSettingsNeedRefresh = false;regionalDisplay = result.display;return result
    }
    func saveRegionalSettings(_ draft:ChatRegionalDraft,original:ChatRegionalSnapshot) async throws -> ChatRegionalSnapshot {
        guard connected,!regionalSettingsBusy,!regionalSettingsNeedRefresh,original.accountGeneration == accountGeneration,original.userID == currentUserID,let api = client else { throw ChatAPIError.connection }
        let patch = try draft.changes(from:original.personal),epoch = accountGeneration;regionalSettingsBusy = true
        defer { if epoch == accountGeneration { regionalSettingsBusy = false } }
        var dispatched = false
        do {
            let fresh = try await api.desktopPersonalSettings();try checkConversationSession(epoch)
            var merged = fresh.Personal
            for (key,value) in patch {
                guard fresh.Personal[key] == original.personal.Personal[key] else { throw ChatTransferError(interfaceKey:"These regional preferences changed elsewhere. Refresh before saving.") }
                merged[key] = .string(value)
            }
            if !patch.isEmpty { try await Self.dispatching(&dispatched) { try await api.applyDesktopPersonalSettings(merged) };try checkConversationSession(epoch) }
            let result = try await ChatConfirmation.settled(after:dispatched) {
                let result = try await readRegionalSettings(api,epoch:epoch)
                for (key,value) in patch { guard result.personal.Personal[key] == .string(value) else { throw ChatAPIError.invalidResponse } }
                return result
            }
            regionalDisplay = result.display;return result
        } catch {
            guard epoch == accountGeneration else { throw CancellationError() }
            if dispatched { ChatLog.unconfirmed(error) }
            if dispatched { regionalSettingsNeedRefresh = true;throw ChatTransferError(interfaceKey:"The regional preference change could not be confirmed. Refresh before trying again.") };throw error
        }
    }
    func saveRegionalTimeZone(_ value:String,original:ChatRegionalSnapshot) async throws -> ChatRegionalSnapshot {
        guard connected,!regionalSettingsBusy,!regionalSettingsNeedRefresh,original.accountGeneration == accountGeneration,original.userID == currentUserID,let api = client else { throw ChatAPIError.connection }
        let epoch = accountGeneration;regionalSettingsBusy = true
        defer { if epoch == accountGeneration { regionalSettingsBusy = false } }
        var dispatched = false
        do {
            let fresh = try await readRegionalSettings(api,epoch:epoch)
            guard fresh.timezone == original.timezone,fresh.policy.allows("timezone"),value == "def" || fresh.zones.contains(where:{$0.value == value}) else { throw ChatTransferError(interfaceKey:"The timezone or its available choices changed. Refresh before saving.") }
            if value != fresh.selectedTimeZone { try await Self.dispatching(&dispatched) { try await api.setProfileTimeZone(value) };try checkConversationSession(epoch) }
            let result = try await ChatConfirmation.settled(after:dispatched) {
                let result = try await readRegionalSettings(api,epoch:epoch)
                guard result.selectedTimeZone == value else { throw ChatAPIError.invalidResponse }
                return result
            }
            regionalDisplay = result.display;return result
        } catch {
            guard epoch == accountGeneration else { throw CancellationError() }
            if dispatched { ChatLog.unconfirmed(error) }
            if dispatched { regionalSettingsNeedRefresh = true;throw ChatTransferError(interfaceKey:"The timezone change could not be confirmed. Refresh before trying again.") };throw error
        }
    }
}


extension NativeChatPreviewModel {
    func launcherCanOpen(_ app:ChatLauncherApplication)->Bool {connected && !connectedThroughRelay && client?.launcherURL(for:app) != nil}
    func loadLauncherApplications() async throws -> ChatLauncherSnapshot {
        guard connected,!launcherBusy,let api = client else {throw ChatAPIError.connection}
        let epoch = accountGeneration;launcherBusy = true
        defer {if epoch == accountGeneration {launcherBusy = false}}
        let applications = try await api.launcherApplications();try checkConversationSession(epoch)
        launcherNeedsRefresh = false;return .init(applications:applications,accountGeneration:epoch)
    }
    func resolveLauncherApplication(_ app:ChatLauncherApplication,original:ChatLauncherSnapshot) async throws -> URL {
        guard connected,!launcherBusy,!launcherNeedsRefresh,original.accountGeneration == accountGeneration,original.applications.contains(app),let api = client else {throw ChatAPIError.connection}
        let epoch = accountGeneration;launcherBusy = true
        defer {if epoch == accountGeneration {launcherBusy = false}}
        let fresh = try await api.launcherApplications();try checkConversationSession(epoch)
        guard let current = fresh.first(where:{$0.appname == app.appname}),current.type == app.type,current.launch_url == app.launch_url,let url = api.launcherURL(for:current) else {throw ChatTransferError(interfaceKey:"This application or its launch route changed. Refresh the list. Unsupported routes can be opened from the official client.")}
        return url
    }
    func saveLauncherOrder(_ names:[String],original:ChatLauncherSnapshot) async throws -> ChatLauncherSnapshot {
        guard connected,!launcherBusy,!launcherNeedsRefresh,original.accountGeneration == accountGeneration,!names.isEmpty,Set(names) == Set(original.applications.map(\.appname)),names.count == original.applications.count,let api = client else {throw ChatAPIError.connection}
        let epoch = accountGeneration;launcherBusy = true
        defer {if epoch == accountGeneration {launcherBusy = false}}
        var dispatched = false
        do {
            let fresh = try await api.launcherApplications();try checkConversationSession(epoch)
            guard fresh.map(\.appname) == original.applications.map(\.appname) else {throw ChatTransferError(interfaceKey:"The application list or order changed elsewhere. Refresh before saving your order.")}
            if names != fresh.map(\.appname) {try await Self.dispatching(&dispatched) { try await api.setLauncherOrder(names) };try checkConversationSession(epoch)}
            let result = try await ChatConfirmation.settled(after:dispatched) {
                let result = try await api.launcherApplications();try checkConversationSession(epoch)
                guard result.map(\.appname) == names else {throw ChatAPIError.invalidResponse}
                return result
            }
            return .init(applications:result,accountGeneration:epoch)
        } catch {
            guard epoch == accountGeneration else {throw CancellationError()}
            if dispatched { ChatLog.unconfirmed(error) }
            if dispatched {launcherNeedsRefresh = true;throw ChatTransferError(interfaceKey:"The application order could not be confirmed. Refresh before changing it again.")};throw error
        }
    }
}


extension NativeChatPreviewModel {
    func canChooseNASFiles(inThread:Bool = false)->Bool {
        guard canInteract,selectedConversationIsWritable,!preparingComposerAttachment,!sending,!isEditingMessage,let channel = selectedChannel,!channel.encrypted,canRead(channel.id),let own = directory.first(where:{$0.user_id == currentUserID}),own.type == "human",own.human_type == "dsm" else {return false}
        return !inThread || canComposeInThread
    }
    private func checkNASContext(channelID:Int64,rootID:Int64?,epoch:Int) throws {
        try checkConversationSession(epoch)
        guard selection == channelID,selectedChannel?.encrypted == false,canRead(channelID),!isEditingMessage,rootID == nil || (threadRoot?.id == rootID && threadRoot?.channel_id == channelID) else {throw ChatTransferError(interfaceKey:"The conversation changed. Reopen the NAS picker before continuing.")}
    }
    func loadNASRoots(channelID:Int64,rootID:Int64?,epoch:Int) async throws -> [ChatNASRoot] {
        guard canChooseNASFiles(inThread:rootID != nil),let api = client else {throw ChatAPIError.connection}
        try checkNASContext(channelID:channelID,rootID:rootID,epoch:epoch)
        let policy = try await api.nasUploadPolicy();try checkNASContext(channelID:channelID,rootID:rootID,epoch:epoch)
        guard policy.allow_ds_upload else {throw ChatTransferError(interfaceKey:"Your server administrator has disabled NAS attachments.")}
        let roots = try await api.nasRoots();try checkNASContext(channelID:channelID,rootID:rootID,epoch:epoch);return roots
    }
    func loadNASFiles(folder:String,offset:Int,channelID:Int64,rootID:Int64?,epoch:Int) async throws -> ChatNASPage {
        guard canChooseNASFiles(inThread:rootID != nil),let api = client else {throw ChatAPIError.connection}
        try checkNASContext(channelID:channelID,rootID:rootID,epoch:epoch)
        let policy = try await api.nasUploadPolicy();try checkNASContext(channelID:channelID,rootID:rootID,epoch:epoch)
        guard policy.allow_ds_upload else {throw ChatTransferError(interfaceKey:"Your server administrator has disabled NAS attachments.")}
        let result = try await api.nasFiles(folder:folder,offset:offset);try checkNASContext(channelID:channelID,rootID:rootID,epoch:epoch);return result
    }
    func stageNASFiles(_ selection:ChatNASSelection) {
        guard canChooseNASFiles(inThread:selection.rootID != nil),selection.accountGeneration == accountGeneration,self.selection == selection.channelID,selection.rootID == nil || threadRoot?.id == selection.rootID,let channel = selectedChannel else {return}
        guard !selection.files.isEmpty else {error = "Choose NAS files to attach.";return}
        let caption = selection.rootID == nil ? draft : replyDraft
        guard ChatMessageText.isAllowed(caption) else {return}
        if let batch = attachmentBatch {
            guard batch.channelID == channel.id,batch.rootID == selection.rootID,attachmentBatchSession == connectionGeneration,!batch.encrypted else {return}
            guard batch.appendNAS(selection.files) else {error = batch.validationError ?? "Could not add these NAS files. No files were added.";return}
        } else {
            let batch = NativeAttachmentBatch(files:[],caption:caption,channelID:channel.id,channelTitle:title(channel),rootID:selection.rootID,encrypted:false,keyEnvelope:channel.channel_key_enc)
            guard batch.appendNAS(selection.files) else {error = batch.validationError ?? "Could not add these NAS files. No files were added.";return}
            attachmentBatch = batch;attachmentBatchSession = connectionGeneration
        }
        error = nil;updateReadingVisibility(active:false,atBottom:false);updateThreadReadingVisibility(active:false,atBottom:false)
    }
    private func checkNASDestination(_ batch:NativeAttachmentBatch,epoch:Int) throws {
        try checkConversationSession(epoch)
        guard let channel = channels.first(where:{ $0.id == batch.channelID }),!channel.encrypted,channel.is_joined != false,canRead(channel),
              batch.rootID.map(deletedPostIDs.contains) != true else {throw ChatTransferError(interfaceKey:"This conversation no longer allows NAS attachments.")}
    }
    func sendReviewedNASFile(_ file:ChatNASFile,batch:NativeAttachmentBatch,caption:String,connectionID:String,epoch:Int) async throws -> ChatPost {
        guard let api = client else {throw ChatNASPreflightFailure(message:NativeLocalizedStrings.text("This NAS file was not sent. Reconnect before continuing."),concernsFile:false)}
        var dispatched = false,readingFile = false
        do {
            try checkNASDestination(batch,epoch:epoch)
            let policy = try await api.nasUploadPolicy();try checkNASDestination(batch,epoch:epoch)
            let users = try await api.users();try checkNASDestination(batch,epoch:epoch)
            guard let own = users.first(where:{$0.user_id == currentUserID}),own.type == "human",own.human_type == "dsm" else {throw ChatTransferError(interfaceKey:"NAS attachments are unavailable for this account.")}
            let channels = try await api.channels();try checkNASDestination(batch,epoch:epoch)
            guard channels.contains(where:{$0.id == batch.channelID && !$0.encrypted && $0.is_closed != true}) else {throw ChatTransferError(interfaceKey:"This conversation no longer allows NAS attachments.")}
            readingFile = true
            let fresh = try await api.nasFileInfo(file.path);try checkNASDestination(batch,epoch:epoch)
            // Choosing the same file again would not make it smaller.
            if file.matchesForSend(fresh),policy.allow_ds_upload,let limit = policy.byteLimit,fresh.additional.size > limit {throw ChatTransferError(message:NativeLocalizedStrings.object("This file is larger than the server allows (%@).",ByteCountFormatter.string(fromByteCount:limit,countStyle:.memory)))}
            guard file.matchesForSend(fresh),policy.allows(fresh) else {throw ChatTransferError(interfaceKey:"The NAS file, permission or size limit changed. Remove this file and select it again.")}
            dispatched = true
            let post = try await api.sendNASFile(fresh,channelID:batch.channelID,caption:caption,connectionID:connectionID,threadID:batch.rootID ?? 0)
            return post
        } catch {
            if dispatched { ChatLog.unconfirmed(error) }
            if !dispatched {throw ChatNASPreflightFailure(message:(error as? LocalizedError)?.errorDescription ?? NativeLocalizedStrings.text("This NAS file was not sent. Select it again after checking the server."),concernsFile:!ChatAttachmentPreflightFailure.isOutsideFile(error,readingFile:readingFile))}
            throw error
        }
    }
}

extension NativeChatPreviewModel {
    func canChooseDriveFiles(inThread:Bool = false)->Bool {canChooseNASFiles(inThread:inThread) && attachmentBatch == nil}
    private func checkDriveContext(channelID:Int64,rootID:Int64?,epoch:Int) throws {
        try checkConversationSession(epoch)
        // A short break in the connection is no other conversation.
        guard liveStatus == .live else { throw ChatAPIError.connection }
        guard canChooseDriveFiles(inThread:rootID != nil),selection == channelID,rootID == nil || threadRoot?.id == rootID else {throw ChatTransferError(interfaceKey:"The conversation changed. Reopen the Drive picker before continuing.")}
    }
    func loadDriveOwners(matching query: String, channelID: Int64, rootID: Int64?, epoch: Int) async throws -> [ChatDriveOwner] {
        try checkDriveContext(channelID: channelID, rootID: rootID, epoch: epoch)
        guard let client else { throw ChatAPIError.connection }
        let owners = try await client.driveOwners(matching: query)
        try checkDriveContext(channelID: channelID, rootID: rootID, epoch: epoch)
        return owners
    }

    func loadDriveLabels(scope: ChatDriveLabel.Scope, offset: Int, channelID: Int64, rootID: Int64?, epoch: Int) async throws -> ChatDriveBrowsePage {
        try checkDriveContext(channelID: channelID, rootID: rootID, epoch: epoch)
        guard let client else { throw ChatAPIError.connection }
        let page = try await client.driveLabels(scope: scope, offset: offset)
        try checkDriveContext(channelID: channelID, rootID: rootID, epoch: epoch)
        return page
    }

    func loadDriveFiles(location:ChatDriveLocation,folderID:String?,offset:Int,channelID:Int64,rootID:Int64?,epoch:Int,labelID:ChatDriveLabel.ID? = nil,query:String? = nil,searchOptions:ChatDriveSearchOptions = .init()) async throws -> ChatDriveBrowsePage {
        try checkDriveContext(channelID:channelID,rootID:rootID,epoch:epoch)
        guard let api = client else {throw ChatAPIError.connection}
        _ = try await api.drivePolicy();try checkDriveContext(channelID:channelID,rootID:rootID,epoch:epoch)
        let page = try await api.driveFiles(location:location,folderID:folderID,offset:offset,labelID:labelID,query:query,searchOptions:searchOptions);try checkDriveContext(channelID:channelID,rootID:rootID,epoch:epoch);return page
    }
    private func driveRecipients(users:[ChatUser],memberIDs:[Int64])->[ChatDriveRecipient] {
        let members = users.filter {memberIDs.contains($0.user_id) && $0.user_id != currentUserID && $0.canStartConversation}
        guard members.allSatisfy({($0.dsm_uid ?? 0) > 0 && !($0.username ?? "").isEmpty}),Set(members.compactMap(\.dsm_uid)).count == members.count else {return []}
        return members.map {.init(chatID:$0.user_id,uid:$0.dsm_uid!,username:$0.username!,name:displayName($0))}.sorted {$0.chatID < $1.chatID}
    }
    func reviewDriveFile(_ selected:ChatDriveFile,channelID:Int64,rootID:Int64?,epoch:Int) async throws -> ChatDriveReview {
        try await reviewDriveSelection(.file(selected), channelID: channelID, rootID: rootID, epoch: epoch)
    }

    func reviewDriveSelection(_ selected: ChatDriveSelection, channelID: Int64, rootID: Int64?, epoch: Int) async throws -> ChatDriveReview {
        try checkDriveContext(channelID:channelID,rootID:rootID,epoch:epoch)
        guard let api = client else {throw ChatAPIError.connection}
        let policy = try await api.drivePolicy();try checkDriveContext(channelID:channelID,rootID:rootID,epoch:epoch)
        let file = try await api.driveFile(id:selected.id,teamFolder:selected.teamFolder);try checkDriveContext(channelID:channelID,rootID:rootID,epoch:epoch)
        if case .file(let listed) = selected, !listed.sameSelection(file) {throw ChatTransferError(interfaceKey:"The file or its access changed. Refresh and select it again.")}
        let users = try await api.users();try checkDriveContext(channelID:channelID,rootID:rootID,epoch:epoch)
        let members = try await api.members(channelID:channelID);try checkDriveContext(channelID:channelID,rootID:rootID,epoch:epoch)
        return .init(file:file,policy:policy,recipients:driveRecipients(users:users,memberIDs:members),memberIDs:members.sorted(),accountGeneration:epoch,channelID:channelID,rootID:rootID,teamFolder:selected.teamFolder)
    }
    /// Reads the reviewed item again, whatever its access is now.
    func refreshDriveReview(_ review:ChatDriveReview) async throws -> ChatDriveReview {
        let channel = review.channelID,root = review.rootID,epoch = review.accountGeneration
        try checkDriveContext(channelID:channel,rootID:root,epoch:epoch)
        if let team = review.teamFolder {return try await reviewDriveSelection(.teamFolder(team),channelID:channel,rootID:root,epoch:epoch)}
        guard let api = client else {throw ChatAPIError.connection}
        let file = try await api.driveFile(id:review.file.id);try checkDriveContext(channelID:channel,rootID:root,epoch:epoch)
        return try await reviewDriveSelection(.file(file),channelID:channel,rootID:root,epoch:epoch)
    }
    func changeDriveAccess(_ review:ChatDriveReview,draft:ChatDriveAccessDraft) async throws -> ChatDriveReview {
        let channel = review.channelID,root = review.rootID,epoch = review.accountGeneration
        try checkDriveContext(channelID:channel,rootID:root,epoch:epoch)
        guard draft.scope != .keep,let api = client else {throw ChatAPIError.invalidResponse}
        let policy = try await api.drivePolicy();try checkDriveContext(channelID:channel,rootID:root,epoch:epoch)
        let users = try await api.users();try checkDriveContext(channelID:channel,rootID:root,epoch:epoch)
        guard users.contains(where:{$0.user_id == currentUserID && $0.type == "human" && $0.human_type == "dsm"}) else {throw ChatAPIError.invalidResponse}
        let channels = try await api.channels();try checkDriveContext(channelID:channel,rootID:root,epoch:epoch)
        guard channels.contains(where:{$0.id == channel && !$0.encrypted && $0.is_closed != true}) else {throw ChatAPIError.invalidResponse}
        let members = try await api.members(channelID:channel);try checkDriveContext(channelID:channel,rootID:root,epoch:epoch)
        let recipients = driveRecipients(users:users,memberIDs:members)
        guard members.sorted() == review.memberIDs,recipients == review.recipients else {throw ChatDriveAccessFailure(uncertain:false,message:NativeLocalizedStrings.text("Conversation members changed. Refresh and review access again."),stale:true)}
        let file = try await api.driveFile(id:review.file.id,teamFolder:review.teamFolder);try checkDriveContext(channelID:channel,rootID:root,epoch:epoch)
        guard review.file.sameSelection(file),let edits = file.permissionEdits(draft,recipients:recipients,policy:policy),!edits.isEmpty else {throw ChatDriveAccessFailure(uncertain:false,message:NativeLocalizedStrings.text("File access or server policy changed. Refresh before continuing."),stale:true)}
        var dispatched = false
        do { try await Self.dispatching(&dispatched) { try await api.updateDriveAccess(id:file.id,edits:edits) } }
        // Several permissions can be partly saved before a refusal.
        catch { throw ChatDriveAccessFailure(uncertain:dispatched || edits.count > 1 && (error as? ChatAPIError)?.isDefiniteRefusal == true,message:error.localizedDescription) }
        do {return try await ChatConfirmation.settled { try await confirmDriveAccess(review,draft:draft,file:file,recipients:recipients,members:members,policy:policy,api:api) }}
        catch {throw ChatDriveAccessFailure(uncertain:true,message:error.localizedDescription)}
    }
    private func confirmDriveAccess(_ review:ChatDriveReview,draft:ChatDriveAccessDraft,file:ChatDriveFile,recipients:[ChatDriveRecipient],members:[Int64],policy:ChatDrivePolicy,api:ChatAPIClient) async throws -> ChatDriveReview {
        let channel = review.channelID,root = review.rootID,epoch = review.accountGeneration
        try checkDriveContext(channelID:channel,rootID:root,epoch:epoch)
        let receipt = try await api.driveFile(id:file.id,teamFolder:review.teamFolder);try checkDriveContext(channelID:channel,rootID:root,epoch:epoch)
        guard receipt.selectable,receipt.name == file.name,receipt.type == file.type,receipt.hash == file.hash,receipt.size == file.size,receipt.confirms(draft,recipients:recipients),receipt.unrelatedPermissionsMatch(file,draft:draft,recipients:recipients) else {throw ChatTransferError(interfaceKey:"The server has not confirmed the access change. Refresh to inspect current access; do not repeat automatically.")}
        return .init(file:receipt,policy:policy,recipients:recipients,memberIDs:members.sorted(),accountGeneration:epoch,channelID:channel,rootID:root,teamFolder:review.teamFolder)
    }
    func insertDriveLink(_ review:ChatDriveReview) async throws {
        let channel = review.channelID,root = review.rootID,epoch = review.accountGeneration
        try checkDriveContext(channelID:channel,rootID:root,epoch:epoch)
        guard let api = client else {throw ChatAPIError.connection}
        let original = root == nil ? draft : replyDraft
        _ = try await api.drivePolicy();try checkDriveContext(channelID:channel,rootID:root,epoch:epoch)
        let users = try await api.users();try checkDriveContext(channelID:channel,rootID:root,epoch:epoch)
        guard users.contains(where:{$0.user_id == currentUserID && $0.type == "human" && $0.human_type == "dsm"}) else {throw ChatTransferError(interfaceKey:"Drive sharing is unavailable for this account.")}
        let channels = try await api.channels();try checkDriveContext(channelID:channel,rootID:root,epoch:epoch)
        guard channels.contains(where:{$0.id == channel && !$0.encrypted && $0.is_closed != true}) else {throw ChatTransferError(interfaceKey:"Drive sharing is unavailable in this conversation.")}
        let file = try await api.driveFile(id:review.file.id,teamFolder:review.teamFolder);try checkDriveContext(channelID:channel,rootID:root,epoch:epoch)
        guard review.file.sameSelection(file) else {throw ChatTransferError(interfaceKey:"The file or its access changed. Refresh and review it again.")}
        let url = try await api.createDriveLink(id:file.id);try checkDriveContext(channelID:channel,rootID:root,epoch:epoch)
        guard (root == nil ? draft : replyDraft).utf8.elementsEqual(original.utf8) else {throw ChatTransferError(interfaceKey:"Your message changed while creating the link. Refresh and review the file again.")}
        let text = original+(original.isEmpty ? "" : "\n")+url.absoluteString
        guard ChatMessageText.isAllowed(text) else {throw ChatTransferError(interfaceKey:"The link would exceed the message limit. Shorten your message and review again.")}
        if root == nil {draft = text} else {replyDraft = text}
    }
}


struct NativeCalendarSnapshot {
    let calendars: [ChatCalendar]
    let timeZoneID: String
    let accountGeneration: Int
    let channelID: Int64
    let postID: Int64
    var reviewRequiredCalendarIDs:Set<String> = []
    var invitees:[ChatCalendarInvitee] = []
}
extension NativeChatPreviewModel {
    func ensureCalendarDetection() async {
        guard connected, !calendarSettingsBusy, let api = client else { return }
        if calendarDetectionTask == nil, Date() >= calendarDetectionRetryDate {
            let epoch = accountGeneration, revision = calendarPreferenceReadRevision
            calendarDetectionTask = Task { [weak self] in
                let enabled = try? await api.calendarDetectionEnabled()
                guard let self, self.connected, self.accountGeneration == epoch,
                      self.calendarPreferenceReadRevision == revision, !self.calendarSettingsBusy else { return }
                if enabled == nil { self.calendarDetectionTask = nil; self.calendarDetectionRetryDate = Date().addingTimeInterval(30) }
                guard self.calendarDetection != enabled else { return }
                self.calendarDetection = enabled
            }
        }
        await calendarDetectionTask?.value
    }
    func loadCalendarDetectionPreference() async throws -> NativeCalendarPreferenceSnapshot {
        try await waitWhile(calendarSettingsBusy)
        guard connected,!calendarSettingsBusy,let api = client else { throw ChatAPIError.connection }
        let epoch = accountGeneration;calendarSettingsBusy = true;calendarPreferenceReadRevision = UUID()
        calendarDetectionTask?.cancel();calendarDetectionTask = nil
        defer { if accountGeneration == epoch { calendarSettingsBusy = false } }
        let enabled = try await api.calendarDetectionEnabled();try checkConversationSession(epoch)
        calendarDetection = enabled;calendarSettingsNeedRefresh = false
        return .init(enabled:enabled,accountGeneration:epoch)
    }
    func saveCalendarDetectionPreference(_ enabled:Bool,original:NativeCalendarPreferenceSnapshot) async throws -> NativeCalendarPreferenceSnapshot {
        guard connected,!calendarSettingsBusy,!calendarSettingsNeedRefresh,original.accountGeneration == accountGeneration,
              original.enabled != enabled,let api = client else { throw ChatAPIError.connection }
        let epoch = accountGeneration;calendarSettingsBusy = true;calendarPreferenceReadRevision = UUID()
        calendarDetectionTask?.cancel();calendarDetectionTask = nil
        var dispatched = false
        defer { if accountGeneration == epoch { calendarSettingsBusy = false } }
        do {
            let before = try await api.calendarDetectionEnabled();try checkConversationSession(epoch)
            guard before == original.enabled else { throw ChatPreferenceUpdateFailure(uncertain:false,message:NativeLocalizedStrings.text("Date detection changed in another client. Refresh before saving.")) }
            try await Self.dispatching(&dispatched) { try await api.setCalendarDetectionEnabled(enabled) };try checkConversationSession(epoch)
            let after = try await ChatConfirmation.settled(after:dispatched) {
                let after = try await api.calendarDetectionEnabled();try checkConversationSession(epoch)
                guard after == enabled else { throw ChatAPIError.invalidResponse }
                return after
            }
            calendarDetection = after
            return .init(enabled:after,accountGeneration:epoch)
        } catch {
            guard accountGeneration == epoch else { throw CancellationError() }
            if dispatched { ChatLog.unconfirmed(error) }
            if dispatched { calendarSettingsNeedRefresh = true;throw ChatPreferenceUpdateFailure(uncertain:true,message:NativeLocalizedStrings.text("The calendar preference change could not be confirmed. Refresh before saving again.")) }
            throw error
        }
    }
    /// The next account has its own answer.
    private func resetCalendarSettings() {
        calendarDetectionTask?.cancel(); calendarDetectionTask = nil; calendarDetectionRetryDate = .distantPast; calendarPreferenceReadRevision = UUID()
        calendarDetection = nil; calendarSettingsBusy = false; calendarSettingsNeedRefresh = false; calendarBusy = false
    }
    private func resetCalendarCreationRecovery() {
        calendarCreationJournal.deactivate(); calendarRecoveryScope = nil
        calendarCreationReceipts = [:]; uncertainCalendarPosts = []; calendarRecoveryError = nil
    }
    func restoreCalendarCreationRecovery(scope: String?) {
        calendarRecoveryScope = scope
        do {
            guard let scope else { throw ChatAPIError.invalidResponse }
            let records = try calendarCreationJournal.activate(scope: scope)
            calendarCreationReceipts = Dictionary(uniqueKeysWithValues: records.map { ($0.id, $0) })
            uncertainCalendarPosts = Set(records.map(\.id)); calendarRecoveryError = nil
        } catch {
            calendarRecoveryError = NativeLocalizedStrings.text("Saved Calendar requests could not be loaded. Event creation is disabled. Restore access to local storage, then refresh saved requests.")
        }
    }
    func refreshCalendarCreationRecovery() { restoreCalendarCreationRecovery(scope: calendarRecoveryScope) }
    func canReviewCalendarEvent(_ post: ChatPost) -> Bool {
        connected && canRead(post.channel_id) && channels.first(where: { $0.id == post.channel_id })?.encrypted == false
    }
    func canCreateCalendarEvent(_ post: ChatPost) -> Bool {
        canReviewCalendarEvent(post) && calendarRecoveryError == nil && !uncertainCalendarPosts.contains(post.id)
    }
    func pendingCalendarCreation(for post: ChatPost) -> ChatCalendarCreationIntent? {
        guard let record = calendarCreationReceipts[post.id], record.channelID == post.channel_id else { return nil }
        return record
    }
    /// Explicit local acknowledgement only. This never creates, deletes, or retries an event.
    func acknowledgeCalendarCreation(for post: ChatPost, reviewed: ChatCalendarCreationIntent, expectedGeneration: Int) throws {
        guard accountGeneration == expectedGeneration, canReviewCalendarEvent(post), !calendarBusy else { throw ChatAPIError.connection }
        refreshCalendarCreationRecovery()
        guard calendarRecoveryError == nil, let record = calendarCreationReceipts[post.id], record == reviewed, record.channelID == post.channel_id else { throw ChatAPIError.invalidResponse }
        let lease = try calendarCreationJournal.acquireActionLease(for: record)
        defer { lease.release() }
        try calendarCreationJournal.remove(record)
        refreshCalendarCreationRecovery()
    }
    func loadCalendarEventOptions(for post: ChatPost,includeShared:Bool = false) async throws -> NativeCalendarSnapshot {
        try await loadCalendarOptions(for: post, kind: .event, includeShared: includeShared)
    }
    func loadCalendarTaskOptions(for post: ChatPost) async throws -> NativeCalendarSnapshot {
        try await loadCalendarOptions(for: post, kind: .todo, includeShared: false)
    }
    private func loadCalendarOptions(for post: ChatPost, kind: ChatCalendar.Kind, includeShared: Bool) async throws -> NativeCalendarSnapshot {
        guard canCreateCalendarEvent(post), !calendarBusy, let api = client, let owner = account?.username else { throw ChatAPIError.connection }
        let epoch = accountGeneration
        calendarBusy = true
        defer { if epoch == accountGeneration { calendarBusy = false } }
        let enabled = try await api.calendarDetectionEnabled(); try checkConversationSession(epoch)
        // This foreground read supersedes a background request from a message row.
        calendarPreferenceReadRevision = UUID()
        calendarDetection = enabled
        guard enabled else { throw ChatCalendarFailure(message: NativeLocalizedStrings.text("Date detection is disabled in your Synology Chat preferences.")) }
        let list = try await api.calendars(kind:kind); try checkConversationSession(epoch)
        let settings = try await api.calendarSettings(); try checkConversationSession(epoch)
        guard Set(list.map(\.id)).count == list.count else { throw ChatAPIError.invalidResponse }
        var calendars:[ChatCalendar] = [],reviewRequired:Set<String> = []
        for calendar in list where includeShared ? calendar.isWritable(kind:kind) : calendar.eligible(owner:owner,kind:kind) {
            do { calendars.append(try await api.privateCalendar(calendar,owner:owner,kind:kind)) }
            catch is CancellationError { throw CancellationError() }
            catch let error as ChatAPIError where error.leavesCalendarUnknown { try checkConversationSession(epoch);throw error }
            catch {
                try checkConversationSession(epoch)
                if includeShared {
                    do {
                        let fresh = try await api.writableCalendar(calendar,kind:kind);try checkConversationSession(epoch)
                        calendars.append(fresh);reviewRequired.insert(fresh.id)
                    } catch is CancellationError { throw CancellationError() }
                    catch let error as ChatAPIError where error.leavesCalendarUnknown { try checkConversationSession(epoch);throw error }
                    catch { /* Unavailable or no longer writable destinations are excluded. */ }
                }
            }
            try checkConversationSession(epoch)
        }
        guard canCreateCalendarEvent(post) else { throw CancellationError() }
        guard !calendars.isEmpty else {
            if kind == .todo {
                throw ChatCalendarFailure(message: NativeLocalizedStrings.text("No writable, unshared task list owned by your account is available."))
            }
            throw ChatCalendarFailure(message:includeShared ? "No writable event calendar is available." : NativeLocalizedStrings.text("No writable, unshared calendar owned by your account is available."))
        }
        // Keep the server's private-calendar order/default while placing other
        // writable destinations after them. Sorting by ID changes the default.
        calendars = calendars.filter { !reviewRequired.contains($0.id) } + calendars.filter { reviewRequired.contains($0.id) }
        let zone = TimeZone(identifier:settings.time_zone)?.identifier ?? TimeZone.current.identifier
        if kind == .todo {
            return .init(calendars:calendars,timeZoneID:zone,accountGeneration:epoch,channelID:post.channel_id,postID:post.id)
        }
        let inviteeDirectory = try await api.users();try checkConversationSession(epoch)
        guard canCreateCalendarEvent(post) else { throw CancellationError() }
        let directoryIDs = Dictionary(grouping:inviteeDirectory,by: \.user_id)
        let directoryNames = Dictionary(grouping:inviteeDirectory.filter { $0.username != nil },by:{ $0.username!.lowercased() })
        let ownID = currentUserID
        let invitees = inviteeDirectory.compactMap { user -> ChatCalendarInvitee? in
            guard user.user_id != ownID,ChatCalendarAttendee.eligible(user),
                  directoryIDs[user.user_id]?.count == 1,
                  user.username.flatMap({ directoryNames[$0.lowercased()]?.count }) == 1,
                  let username = user.username,let attendee = try? ChatCalendarAttendee.dsm(userID:user.user_id,username:username) else { return nil }
            return .init(attendee:attendee,name:displayName(user))
        }
        return .init(calendars:calendars,timeZoneID:zone,accountGeneration:epoch,channelID:post.channel_id,postID:post.id,reviewRequiredCalendarIDs:reviewRequired,invitees:invitees)
    }
    func createCalendarEvent(_ draft: ChatCalendarDraft, post: ChatPost, snapshot: NativeCalendarSnapshot,sharedCalendarReview:String? = nil,invitationReview:ChatCalendarDraft? = nil) async throws -> ChatCalendarEvent {
        guard canCreateCalendarEvent(post), !calendarBusy, snapshot.accountGeneration == accountGeneration,
              snapshot.channelID == post.channel_id, snapshot.postID == post.id,
              let calendar = snapshot.calendars.first(where: { $0.id == draft.calendarID }),
              let api = client, let owner = account?.username else { throw ChatAPIError.connection }
        let requiresReview = snapshot.reviewRequiredCalendarIDs.contains(calendar.id)
        guard !requiresReview || sharedCalendarReview == calendar.id else {
            throw ChatCalendarFailure(message:NativeLocalizedStrings.text("Review this calendar's visibility before creating the event. People with access may see it and receive Calendar notifications."))
        }
        guard draft.attendees.isEmpty || invitationReview == draft else {
            throw ChatCalendarFailure(message:NativeLocalizedStrings.text("Review the invitees and event details before creating this event. Calendar may send invitations."))
        }
        _ = try draft.parameters(calendar: calendar)
        let organizerName = directory.first(where:{ $0.user_id == currentUserID })?.username ?? owner
        let epoch = accountGeneration
        calendarBusy = true
        defer { if epoch == accountGeneration { calendarBusy = false } }
        guard try await api.calendarDetectionEnabled() else { throw ChatCalendarFailure(message: NativeLocalizedStrings.text("Date detection was disabled elsewhere. No event was created.")) }
        try checkConversationSession(epoch)
        let fresh:ChatCalendar
        if requiresReview { fresh = try await api.writableCalendar(calendar) }
        else { fresh = try await api.privateCalendar(calendar,owner:owner) }
        try checkConversationSession(epoch)
        if draft.attendees.contains(where:{ $0.kind == .dsm }) {
            guard let ownerID = currentUserID else { throw ChatAPIError.connection }
            let users = try await api.users();try checkConversationSession(epoch)
            try ChatCalendarAttendee.requireCurrentUsers(draft.attendees,users:users,ownerID:ownerID,ownerName:organizerName)
        }
        return try await submitCalendarCreation(post:post,epoch:epoch,unconfirmed: {
            draft.attendees.isEmpty ? NativeLocalizedStrings.text("The event request was sent, but its result could not be confirmed. Check Synology Calendar before creating another event from this message. This request will not be retried.")
                : "The event or its invitations could not be confirmed. Check the event and invitation status in Synology Calendar before creating another event. This request will not be repeated."
        }) { dispatched in
            let receipt = try await Self.dispatching(&dispatched) { try await api.createCalendarEvent(draft, calendar:fresh) };try checkConversationSession(epoch)
            return try await ChatConfirmation.settled {
                let canonical = try await api.calendarEvent(receipt);try checkConversationSession(epoch)
                guard canonical.evt_id == receipt.evt_id, try canonical.matches(draft,calendar:fresh,organizer:organizerName) else { throw ChatAPIError.invalidResponse }
                return canonical
            }
        }
    }

    func createCalendarTask(_ draft: ChatCalendarTaskDraft, post: ChatPost, snapshot: NativeCalendarSnapshot) async throws -> ChatCalendarTask {
        guard canCreateCalendarEvent(post), !calendarBusy, snapshot.accountGeneration == accountGeneration,
              snapshot.channelID == post.channel_id, snapshot.postID == post.id,
              let list = snapshot.calendars.first(where: { $0.id == draft.listID }),
              let api = client, let owner = account?.username else { throw ChatAPIError.connection }
        _ = try draft.parameters(list:list)
        let epoch = accountGeneration
        calendarBusy = true
        defer { if epoch == accountGeneration { calendarBusy = false } }
        guard try await api.calendarDetectionEnabled() else {
            throw ChatCalendarFailure(message: NativeLocalizedStrings.text("Date detection was disabled elsewhere. No task was created."))
        }
        try checkConversationSession(epoch)
        let fresh = try await api.privateCalendar(list,owner:owner,kind:.todo)
        try checkConversationSession(epoch)
        _ = try api.requestForCall(api:"SYNO.Cal.Todo",method:"create",version:5,parameters:draft.parameters(list:fresh))
        return try await submitCalendarCreation(post:post,epoch:epoch,unconfirmed: {
            NativeLocalizedStrings.text("The task request could not be confirmed. Check Synology Calendar before creating another item from this message. The request will not be repeated.")
        }) { dispatched in
            let id = try await Self.dispatching(&dispatched) { try await api.sendCalendarTask(draft,list:fresh) }
            return try await ChatConfirmation.settled { try await api.confirmCalendarTask(id,draft,list:fresh,owner:owner,checkSession:{ try self.checkConversationSession(epoch) }) }
        }
    }

    private func submitCalendarCreation<Result>(post: ChatPost, epoch: Int, unconfirmed: () -> String,
                                                 create: (inout Bool) async throws -> Result) async throws -> Result {
        var dispatched = false
        var savedReceipt: ChatCalendarCreationIntent?
        var actionLease: ChatAccountActionLease?
        let receiptScope = calendarCreationJournal.accountScope
        defer { actionLease?.release() }
        do {
            try checkConversationSession(epoch)
            guard canCreateCalendarEvent(post) else { throw CancellationError() }
            let pending = ChatCalendarCreationIntent(post: post)
            actionLease = try calendarCreationJournal.acquireActionLease(for: pending)
            refreshCalendarCreationRecovery()
            guard canCreateCalendarEvent(post) else { throw ChatAPIError.connection }
            try calendarCreationJournal.remember(pending)
            savedReceipt = pending
            calendarCreationReceipts[post.id] = pending
            try checkConversationSession(epoch)
            uncertainCalendarPosts.insert(post.id)
            try checkConversationSession(epoch)
            guard canReviewCalendarEvent(post),pendingCalendarCreation(for:post) == pending else { throw CancellationError() }
            let canonical = try await create(&dispatched)
            try checkConversationSession(epoch)
            try calendarCreationJournal.remove(pending)
            uncertainCalendarPosts.remove(post.id); calendarCreationReceipts.removeValue(forKey: post.id)
            return canonical
        } catch {
            if dispatched { ChatLog.unconfirmed(error) }
            if !dispatched, let savedReceipt {
                try? calendarCreationJournal.removeUndispatched(savedReceipt, originalScope: receiptScope)
                if epoch == accountGeneration { refreshCalendarCreationRecovery() }
            }
            guard epoch == accountGeneration else {
                // Published receipt state can invoke synchronous subscribers
                // that sign out. Rebuild only the active scope after unwinding.
                if connected { refreshCalendarCreationRecovery() }
                else { resetCalendarCreationRecovery() }
                throw CancellationError()
            }
            if dispatched {
                throw ChatCalendarFailure(message:unconfirmed())
            }
            throw error
        }
    }
}


extension NativeChatPreviewModel {
    private func resetPromotionRecovery() {
        promotionJournal.deactivate();promotionRecoveryScope = nil;pendingPromotions = [:];promotionRecoveryError = nil
    }
    func restorePromotionRecovery(scope:String?) {
        promotionRecoveryScope = scope;pendingPromotions = [:]
        guard let scope else { promotionRecoveryError = NativeLocalizedStrings.text("The account could not be identified for conversion recovery. Conversions are disabled.");return }
        do {
            pendingPromotions = Dictionary(uniqueKeysWithValues:try promotionJournal.activate(scope:scope).map { ($0.sourceID,ChatChannelPromotionAttempt(intent:$0,accountGeneration:accountGeneration,reviewedName:nil)) })
            promotionRecoveryError = nil
        } catch { promotionRecoveryError = NativeLocalizedStrings.text("Saved conversion state could not be loaded. Conversions are disabled. Resolve the storage problem and refresh saved state; no request will be repeated.") }
    }
    func refreshPromotionRecovery(expectedGeneration:Int? = nil) throws {
        try Task.checkCancellation()
        guard expectedGeneration == nil || expectedGeneration == accountGeneration else { throw CancellationError() }
        guard connected,!channelManagementBusy else { throw ChatAPIError.connection }
        restorePromotionRecovery(scope:promotionRecoveryScope)
        if let error = promotionRecoveryError { throw ChatTransferError(message:error) }
    }
    func acknowledgePromotionOutcome(_ intent:ChatChannelPromotionIntent,epoch:Int) throws {
        guard connected,epoch == accountGeneration,!channelManagementBusy,promotionRecoveryError == nil,
              pendingPromotions[intent.sourceID]?.intent == intent else { throw ChatAPIError.connection }
        do { try promotionJournal.remove(intent) }
        catch { promotionRecoveryError = NativeLocalizedStrings.text("Saved conversion state could not be updated. Resolve the storage problem and refresh saved state.");throw error }
        pendingPromotions.removeValue(forKey:intent.sourceID)
    }
    func canPromoteConversation(_ channel: ChatChannel) -> Bool {
        canInteract && selection == channel.id && channel.supportsPromotion && canRead(channel.id)
        && !sending && !uploading && !uploads.isActive(in: channel.id) && !isEditingMessage && !preparingComposerAttachment && attachmentBatch == nil
        && !channelManagementBusy && !conversationOrganizationBusy && promotionRecoveryError == nil && pendingPromotions[channel.id] == nil
        && pendingHistoryArchives[channel.id] == nil && pendingChannelClosures[channel.id] == nil
        && channelPermissions?.allows("channel_create") == true
    }
    func loadPromotionSnapshot(channelID: Int64) async throws -> ChatChannelPromotionSnapshot {
        guard let channel = channels.first(where: { $0.id == channelID }), canPromoteConversation(channel), let api = client, let me = currentUserID else { throw ChatAPIError.connection }
        let epoch = accountGeneration; channelManagementBusy = true
        defer { if epoch == accountGeneration { channelManagementBusy = false } }
        let permissions = try await api.channelPermissions(); try checkConversationSession(epoch)
        guard permissions.allows("channel_create") else { throw ChatTransferError(interfaceKey: "Your account cannot create private channels.") }
        let list = try await api.channels(); try checkConversationSession(epoch)
        guard Set(list.map(\.id)).count == list.count, let fresh = list.first(where: { $0.id == channelID }), fresh.supportsPromotion, fresh.encrypted == channel.encrypted, fresh.channel_key_enc == channel.channel_key_enc, selection == channelID else { throw ChatTransferError(interfaceKey: "This conversation changed or is no longer available.") }
        let ids = try await api.members(channelID: channelID); try checkConversationSession(epoch)
        let people = try await api.users(); try checkConversationSession(epoch)
        guard Set(people.map(\.user_id)).count == people.count, !ids.isEmpty, ids.count <= 1000, Set(ids).count == ids.count, ids.allSatisfy({ $0 > 0 }), ids.contains(me) else { throw ChatTransferError(interfaceKey: "The conversation's current members could not be verified as available Chat users.") }
        guard selection == channelID, channels.first(where: { $0.id == channelID })?.supportsPromotion == true else { throw CancellationError() }
        channelPermissions = permissions
        // Deactivated people stay listed, but only people who can still use Chat are invited to a new channel.
        let unavailable = Set(ids).subtracting(people.filter(\.canStartConversation).map(\.user_id)).subtracting([me])
        return .init(channel: fresh, memberIDs: Set(ids), memberNames: Dictionary(uniqueKeysWithValues: people.filter { ids.contains($0.user_id) }.map { ($0.user_id, displayName($0)) }), accountGeneration: epoch, unavailableIDs: unavailable, users: people)
    }
    @discardableResult func promoteConversation(_ original: ChatChannelPromotionSnapshot, draft: ChatChannelPromotionDraft) async throws -> ChatChannel {
        try draft.validate(); let draft = draft.normalized
        guard original.accountGeneration == accountGeneration, let channel = channels.first(where: { $0.id == original.channel.id }), canPromoteConversation(channel), let api = client, let me = currentUserID else { throw ChatAPIError.connection }
        // This read refreshes ACL, membership and availability immediately before dispatch.
        let fresh = try await loadPromotionSnapshot(channelID: original.channel.id)
        // A new encrypted channel needs its own key and is made by the encrypted creation path.
        guard draft.mode == .convert || !original.channel.encrypted else { throw ChatAPIError.unsupportedAPI }
        let target = draft.targetMembers(from: original)
        guard fresh.accountGeneration == original.accountGeneration, fresh.memberIDs == original.memberIDs, fresh.unavailableIDs == original.unavailableIDs, fresh.channel.encrypted == original.channel.encrypted,
              original.confirmsPeople(draft.addedMemberIDs, in: fresh.users),
              draft.mode != .newChannel || target == [me] || channelPermissions?.allows("channel_invite") == true else { throw ChatChannelPromotionFailure(uncertain: false, message: NativeLocalizedStrings.text("Members or permissions changed. Reopen this form before continuing.")) }
        let epoch = accountGeneration; channelManagementBusy = true
        defer { if epoch == accountGeneration { channelManagementBusy = false } }
        var receipt = try ChatChannelPromotionIntent(snapshot:fresh,draft:draft)
        let receiptScope = promotionJournal.accountScope
        do { try promotionJournal.remember(receipt) }
        catch { promotionRecoveryError = NativeLocalizedStrings.text("The conversion was not sent because its recovery record could not be saved. Resolve the storage problem and refresh saved state.");throw error }
        pendingPromotions[channel.id] = .init(intent:receipt,accountGeneration:epoch,reviewedName:draft.name)
        var dispatched = false
        do {
            try checkConversationSession(epoch)
            switch draft.mode {
            case .convert:
                try await Self.dispatching(&dispatched) { try await api.promoteConversation(channelID: channel.id, name: draft.name, purpose: draft.purpose) }
            case .newChannel:
                // Only a refused creation arrives as a refusal. A later failure names the channel that was made.
                let created = try await Self.dispatching(&dispatched) { try await api.createNamedChannel(name:draft.name,purpose:draft.purpose,kind:.private,
                    onCreated:{ id in
                        let updated = try receipt.withTarget(id)
                        do { try self.promotionJournal.replaceInScope(receipt,with:updated,originalScope:receiptScope) }
                        catch {
                            if epoch == self.accountGeneration { self.promotionRecoveryError = NativeLocalizedStrings.integer("Channel %lld was created, but its recovery checkpoint could not be saved. Joining and invitations stopped. Resolve storage and refresh saved state.",id) }
                            throw error
                        }
                        receipt = updated
                        if epoch == self.accountGeneration { self.pendingPromotions[channel.id] = .init(intent:updated,accountGeneration:epoch,reviewedName:draft.name) }
                    },checkContinuation:{ try self.checkConversationSession(epoch) }) }
                try checkConversationSession(epoch)
                let sourceMembers = try await api.members(channelID: channel.id); try checkConversationSession(epoch)
                let targetMembers = try await api.members(channelID: created.id); try checkConversationSession(epoch)
                let permissions = try await api.channelPermissions(); try checkConversationSession(epoch)
                let current = try await api.channels(); try checkConversationSession(epoch)
                let people = try await api.users(); try checkConversationSession(epoch)
                guard Set(current.map(\.id)).count == current.count, current.first(where: { $0.id == channel.id })?.supportsPromotion == true,
                      current.first(where: { $0.id == created.id }).map({ draft.matches($0) }) == true,
                      target.allSatisfy({ id in people.contains { $0.user_id == id && $0.canStartConversation } }),
                      Set(sourceMembers) == original.memberIDs, sourceMembers.count == original.memberIDs.count, Set(targetMembers) == [me], targetMembers.count == 1,
                      selection == channel.id, canInteract, permissions.allows("channel_create"),
                      target == [me] || permissions.allows("channel_invite") else { throw ChatAPIError.invalidResponse }
                let invite = target.subtracting([me])
                if !invite.isEmpty { try await api.inviteChannelMembers(invite, channel: created) }
            }
            try checkConversationSession(epoch)
            return try await ChatConfirmation.settled { try await confirmPromotion(channelID: channel.id, epoch: epoch, api: api) }
        } catch {
            if dispatched { ChatLog.unconfirmed(error) }
            if !dispatched {
                do {
                    try promotionJournal.removeUndispatched(receipt,originalScope:receiptScope)
                    if epoch == accountGeneration { pendingPromotions.removeValue(forKey:channel.id) }
                } catch { if epoch == accountGeneration { promotionRecoveryError = NativeLocalizedStrings.text("Saved conversion state could not be updated. Resolve storage and refresh saved state.") } }
            }
            guard epoch == accountGeneration else { throw CancellationError() }
            if !dispatched { throw error }
            throw ChatChannelPromotionFailure(uncertain: true, message: promotionRecoveryError ?? NativeLocalizedStrings.text("The channel request was sent, but the result could not be fully confirmed. Its recovery record survives restarting. Check status before taking further action; nothing will be repeated automatically."))
        }
    }
    @discardableResult func checkPromotionStatus(channelID: Int64,expectedGeneration:Int? = nil) async throws -> ChatChannel {
        try Task.checkCancellation()
        guard expectedGeneration == nil || expectedGeneration == accountGeneration else { throw CancellationError() }
        guard connected, !channelManagementBusy, pendingPromotions[channelID] != nil, let api = client else { throw ChatAPIError.connection }
        if promotionRecoveryScope != nil { try refreshPromotionRecovery() }
        let epoch = accountGeneration; channelManagementBusy = true
        defer { if epoch == accountGeneration { channelManagementBusy = false } }
        return try await confirmPromotion(channelID: channelID, epoch: epoch, api: api)
    }
    private func confirmPromotion(channelID: Int64, epoch: Int, api: ChatAPIClient) async throws -> ChatChannel {
        guard let attempt = pendingPromotions[channelID], attempt.accountGeneration == epoch,let me = currentUserID,attempt.intent.memberIDs.contains(me), let targetID = attempt.targetID else { throw ChatTransferError(interfaceKey: "Creation has no confirmed channel ID. Inspect the channel list in Synology Chat before creating anything else.") }
        let list = try await api.channels(); try checkConversationSession(epoch)
        guard Set(list.map(\.id)).count == list.count, let target = list.first(where: { $0.id == targetID }), attempt.intent.matches(target) else { throw ChatTransferError(interfaceKey: "The private channel is not yet confirmed with the requested details. Check Synology Chat; the request will not be resent.") }
        let members = try await api.members(channelID: targetID); try checkConversationSession(epoch)
        guard attempt.intent.matchesTargetMembers(members) else { throw ChatTransferError(interfaceKey: "The channel exists, but its members differ from the reviewed list. Manage its members in Synology Chat; status checking never sends invitations.") }
        if attempt.intent.mode == .newChannel {
            guard let source = list.first(where: { $0.id == channelID }), source.supportsPromotion, !source.encrypted else { throw ChatAPIError.invalidResponse }
            let sourceMembers = try await api.members(channelID: channelID); try checkConversationSession(epoch)
            guard attempt.intent.matchesSourceMembers(sourceMembers) else { throw ChatAPIError.invalidResponse }
        }
        channelNames.removeValue(forKey: targetID)
        channels = list.sorted { title($0).localizedCaseInsensitiveCompare(title($1)) == .orderedAscending }
        setMemberIDs(members, channelID: targetID)
        do { try promotionJournal.remove(attempt.intent);pendingPromotions.removeValue(forKey:channelID) }
        catch { promotionRecoveryError = NativeLocalizedStrings.text("The private channel is verified, but saved recovery state could not be updated. Resolve storage and refresh saved state before another conversion.") }
        // Keep the user's current destination when recovering status elsewhere, and an edit that is still open.
        if attempt.intent.mode == .newChannel, selection == channelID, !isEditingMessage { selection = targetID }
        return target
    }
}


extension NativeChatPreviewModel {
    func botAttachments(for post: ChatPost) -> [ChatBotAttachment] {
        guard connected, canRead(post.channel_id), channels.first(where: { $0.id == post.channel_id })?.encrypted == false,
              post.props?.encrypted != true, (post.delete_at ?? 0) == 0 else { return [] }
        return (post.props?.attachments ?? []).prefix(100).enumerated().compactMap {
            guard case .object = $0.element else { return nil }
            return .init(index: $0.offset, raw: $0.element)
        }
    }
    private func botActionContextValid(_ post: ChatPost) -> Bool {
        connected && canInteract && selection == post.channel_id && canRead(post.channel_id)
        && channels.first(where: { $0.id == post.channel_id })?.encrypted == false
        && post.props?.encrypted != true && post.props?.forward == nil && post.type != "system"
        && (post.delete_at ?? 0) == 0 && !deletedPostIDs.contains(post.id)
        && (posts.contains { $0.id == post.id } || threadRoot?.id == post.id || replies.contains { $0.id == post.id })
        && (!post.isReply || threadRoot?.id == post.thread_id)
    }
    func canTriggerBotAction(_ post: ChatPost, selection: ChatBotActionSelection) -> Bool {
        botActionContextValid(post) && canAct(on: post) && !botActionsPending.contains(post.id)
        && botActionRecoveryError == nil && pendingBotActionReceipts[post.id] == nil
        && uncertainBotActions[post.id] == nil && selection.matches(post) && (try? selection.payload()) != nil
    }
    func triggerBotAction(_ post: ChatPost, selection: ChatBotActionSelection) async throws {
        guard canTriggerBotAction(post, selection: selection), let api = client else { throw ChatAPIError.connection }
        let epoch = accountGeneration
        botActionsPending.insert(post.id); pendingMessageActions.insert(post.id); botActionStatus[post.id] = nil
        defer { if epoch == accountGeneration { botActionsPending.remove(post.id); pendingMessageActions.remove(post.id) } }
        var dispatched = false, acknowledged = false
        do {
            let (fresh, key) = try await readBotActionMessage(post, using: api, epoch: epoch)
            applyCanonical(fresh, readKey: key)
            guard fresh.creator_id == post.creator_id, fresh.thread_id ?? 0 == post.thread_id ?? 0,
                  botActionContextValid(fresh), selection.matches(fresh) else {
                throw ChatBotActionFailure(uncertain: false, message: NativeLocalizedStrings.text("This message or action changed. Review the updated message before choosing an action."))
            }
            // Persist uncertainty before the request can leave this process.
            // The receipt contains only context IDs and a card fingerprint.
            let receipt = try ChatBotActionIntent(post: fresh, selection: selection), scope = botActionJournal.accountScope
            try botActionJournal.remember(receipt)
            pendingBotActionReceipts[post.id] = receipt
            uncertainBotActions[post.id] = selection
            do { try await Self.dispatching(&dispatched) { try await api.triggerBotAttachment(postID: post.id, selection: selection) } }
            catch where !dispatched {
                guard epoch == accountGeneration else { try? botActionJournal.removeUndispatched(receipt, originalScope: scope); throw CancellationError() }
                try retireBotActionReceipt(receipt)
                uncertainBotActions.removeValue(forKey: post.id)
                throw error
            }
            acknowledged = true
            guard epoch == accountGeneration else { throw CancellationError() }
            try retireBotActionReceipt(receipt)
            uncertainBotActions.removeValue(forKey: post.id)
            try checkConversationSession(epoch)
            botActionStatus[post.id] = "Action sent"
            guard botActionContextValid(fresh), canonicalReadKeys[post.id] == key else { return }
            do {
                let updated = try await api.post(channelID: post.channel_id, postID: post.id, threadID: post.isReply ? post.thread_id : nil)
                try checkConversationSession(epoch)
                guard botActionContextValid(fresh), canonicalReadKeys[post.id] == key else { return }
                applyCanonical(updated, readKey: key)
            } catch is CancellationError { throw CancellationError() }
            catch { if epoch == accountGeneration { botActionStatus[post.id] = "Action sent. Refresh the message to check for updates." } }
        } catch {
            guard epoch == accountGeneration else { throw CancellationError() }
            if acknowledged { throw error }
            // The status stays with the message, also when its row is no longer on screen.
            if dispatched { ChatLog.unconfirmed(error) }
            if dispatched {
                let message: String
                if case ChatAPIError.server(701) = error { message = NativeLocalizedStrings.text("The integration’s server did not respond, so the result of this action is unknown. Check the message and integration before trying again. This action will not be repeated automatically.") }
                else { message = NativeLocalizedStrings.text("The action was sent, but its result is unknown. Check the message and integration before trying again. This action will not be repeated automatically.") }
                botActionStatus[post.id] = message
                throw ChatBotActionFailure(uncertain: true, message: message)
            }
            if error is CancellationError || !botActionContextValid(post) { botActionStatus[post.id] = NativeLocalizedStrings.text("The action was not sent. Choose it again.") }
            throw error
        }
    }
    /// Reads the message again when a live update, such as a reaction, replaced the first read.
    private func readBotActionMessage(_ post: ChatPost, using api: ChatAPIClient, epoch: Int) async throws -> (post: ChatPost, key: UUID) {
        for _ in 0..<3 {
            let key = UUID(); canonicalReadKeys[post.id] = key
            let fresh = try await api.post(channelID: post.channel_id, postID: post.id, threadID: post.isReply ? post.thread_id : nil)
            try checkConversationSession(epoch)
            guard botActionContextValid(post) else { throw CancellationError() }
            if canonicalReadKeys[post.id] == key { return (fresh, key) }
        }
        throw ChatBotActionFailure(uncertain: false, message: NativeLocalizedStrings.text("This message or action changed. Review the updated message before choosing an action."))
    }
    /// Clears only the saved warning. Nothing is sent.
    func acknowledgeBotActionOutcome(_ receipt: ChatBotActionIntent) throws {
        guard connected, botActionRecoveryError == nil, !botActionsPending.contains(receipt.postID), pendingBotActionReceipts[receipt.postID] == receipt else { throw ChatAPIError.connection }
        try retireBotActionReceipt(receipt)
        uncertainBotActions.removeValue(forKey: receipt.postID); botActionStatus.removeValue(forKey: receipt.postID)
    }
    func canCheckBotActionMessage(_ post: ChatPost) -> Bool {
        botActionContextValid(post) && botActionRecoveryError == nil && !botActionsPending.contains(post.id) && !pendingMessageActions.contains(post.id)
    }
    func checkBotActionMessage(_ post: ChatPost) async throws {
        guard canCheckBotActionMessage(post), let api = client else { throw ChatAPIError.connection }
        let epoch = accountGeneration
        botActionsPending.insert(post.id); pendingMessageActions.insert(post.id)
        defer { if epoch == accountGeneration { botActionsPending.remove(post.id); pendingMessageActions.remove(post.id) } }
        let (fresh, key) = try await readBotActionMessage(post, using: api, epoch: epoch)
        applyCanonical(fresh, readKey: key)
        if let pending = pendingBotActionReceipts[post.id], pending.matches(fresh), (fresh.delete_at ?? 0) == 0 {
            botActionStatus[post.id] = "The message is unchanged. The previous action's result is still unknown; check the integration."
        } else {
            if let pending = pendingBotActionReceipts[post.id] { try retireBotActionReceipt(pending) }
            uncertainBotActions.removeValue(forKey: post.id)
            botActionStatus[post.id] = "Message refreshed. Review any updated actions."
        }
    }
    private func retireBotActionReceipt(_ receipt: ChatBotActionIntent) throws {
        do { try botActionJournal.remove(receipt); pendingBotActionReceipts.removeValue(forKey: receipt.postID) }
        catch {
            botActionRecoveryError = NativeLocalizedStrings.text("Saved integration action state could not be updated. Reconnect after resolving the storage problem; no action will be repeated automatically.")
            throw error
        }
    }
    private func resetBotActionRecovery() {
        botActionJournal.deactivate(); pendingBotActionReceipts = [:]; botActionRecoveryError = nil
        botActionsPending = []; uncertainBotActions = [:]; botActionStatus = [:]
    }
    func restoreBotActionRecovery(scope: String?) {
        guard let scope else { botActionRecoveryError = NativeLocalizedStrings.text("The account could not be identified for integration action recovery."); return }
        do {
            pendingBotActionReceipts = Dictionary(uniqueKeysWithValues: try botActionJournal.activate(scope: scope).map { ($0.postID, $0) })
            botActionRecoveryError = nil
            for postID in pendingBotActionReceipts.keys {
                botActionStatus[postID] = "An earlier integration action has an unknown result. Check the message and integration before choosing another action."
            }
        } catch {
            botActionRecoveryError = NativeLocalizedStrings.text("Saved integration actions could not be loaded. Actions are disabled; keep the recovery file and reconnect after resolving the storage problem.")
        }
    }
}


extension NativeChatPreviewModel {
    private func resetSlashRecovery() {
        slashActionJournal.deactivate();slashRecoveryScope = nil
        pendingSlashInvocations = [:];uncertainSlashInvocations = [];slashRecoveryError = nil;slashCommandRequest = nil;slashBusy = false;submittedSlashCommand = nil
    }
    func restoreSlashRecovery(scope:String?) {
        slashRecoveryScope = scope;pendingSlashInvocations = [:];uncertainSlashInvocations = []
        guard let scope else { slashRecoveryError = NativeLocalizedStrings.text("The account could not be identified for command recovery. Integration commands are disabled.");return }
        do {
            let records = try slashActionJournal.activate(scope:scope)
            pendingSlashInvocations = Dictionary(uniqueKeysWithValues:records.map { ($0.id,$0) })
            uncertainSlashInvocations = Set(pendingSlashInvocations.keys);slashRecoveryError = nil
        } catch { slashRecoveryError = NativeLocalizedStrings.text("Saved command state could not be loaded. Integration commands are disabled. Keep the recovery file, resolve the storage problem and refresh saved command state.") }
    }
    func refreshSlashRecovery(_ request:NativeSlashCommandRequest) throws {
        guard !slashBusy,slashCommandRequest?.id == request.id,slashContextCurrent(request) else { throw ChatAPIError.connection }
        restoreSlashRecovery(scope:slashRecoveryScope)
        if let error = slashRecoveryError { throw ChatTransferError(message:error) }
    }
    /// Local acknowledgement only. It never dispatches the old command or reconstructs its arguments.
    func acknowledgeSlashOutcome(_ receipt:ChatSlashActionIntent,request:NativeSlashCommandRequest) throws {
        guard !slashBusy,slashRecoveryError == nil,slashCommandRequest?.id == request.id,slashContextCurrent(request),
              receipt.channelID == request.channel.id,pendingSlashInvocations[receipt.id] == receipt else { throw ChatAPIError.connection }
        do { try slashActionJournal.remove(receipt) }
        catch { slashRecoveryError = NativeLocalizedStrings.text("Saved command state could not be updated. Resolve the storage problem and refresh saved command state before running integration commands.");throw error }
        pendingSlashInvocations.removeValue(forKey:receipt.id);uncertainSlashInvocations.remove(receipt.id)
    }
    var availableSlashCommands: [ChatSlashCommand] { (try? ChatSlashCommand.catalogue(users: directory, encrypted: selectedChannel?.encrypted == true, customJitsi: serverPolicy.allowCustomJitsi == true)) ?? [] }
    func canOpenSlashCommands(inThread: Bool = false) -> Bool {
        connected && selectedConversationIsWritable && !sending && !slashBusy && slashCommandRequest == nil && !isEditingMessage && !preparingComposerAttachment && attachmentBatch == nil
        && selectedChannel.map { canRead($0.id) } == true && (!inThread || threadRoot?.channel_id == selection)
    }
    private func slashContextCurrent(_ request: NativeSlashCommandRequest) -> Bool {
        connected && request.accountGeneration == accountGeneration && selection == request.channel.id && canRead(request.channel.id)
        && (request.rootID == nil || threadRoot?.id == request.rootID)
        && selectedChannel?.type == request.channel.type && selectedChannel?.encrypted == request.channel.encrypted
        && selectedChannel?.channel_key_enc == request.channel.channel_key_enc
    }
    /// Runs, opens or reviews the command in the composer. Returns false when the text names
    /// no command and the caller should send it as a message.
    private func submitSlashCommand(inThread: Bool) async throws -> Bool {
        if let command = takeSlashCommand(inThread: inThread) { await runSubmittedSlashCommand(command); return true }
        let text = inThread ? replyDraft : draft, name = ChatSlashSyntax.name(text)
        if ChatSlashSyntax.isBare(text), canOpenSlashCommands(inThread: inThread), let channelID = selection, availableSlashCommands.contains(where: { $0.name == name && $0.kind == .help }) {
            guard openHelpPage(MenuBuilder.helpPage) else { throw ChatTransferError(interfaceKey: "Chat Help could not be opened.") }
            clearComposerDraft(ifUnchanged: text, channelID: channelID, rootID: inThread ? threadRoot?.id : nil)
            error = nil
            return true
        }
        return try await prepareSlashCommands(inThread: inThread, fromComposer: true)
    }
    /// Takes a complete server command out of the composer. Anything that needs the command window
    /// stays there: text that only starts like a command, an earlier attempt without a known result, unreadable saved state, or an encrypted
    /// conversation, whose text would leave without encryption.
    private func takeSlashCommand(inThread: Bool) -> NativeSubmittedSlashCommand? {
        let text = inThread ? replyDraft : draft
        guard let name = ChatSlashSyntax.name(text), ChatSlashSyntax.isComplete(text), canOpenSlashCommands(inThread: inThread), canInteract, slashRecoveryError == nil,
              ChatMessageText.isAllowed(text), let channel = selectedChannel, !channel.encrypted,
              let command = availableSlashCommands.first(where: { $0.name == name }), case .server(let userID) = command.kind,
              !pendingSlashInvocations.values.contains(where: { $0.channelID == channel.id && $0.commandUserID == userID }) else { return nil }
        let submitted = NativeSubmittedSlashCommand(channelID: channel.id, rootID: inThread ? threadRoot?.id : nil, command: command, text: text, accountGeneration: accountGeneration,
                                                    settles: Set(textNotices(at: .init(channelID: channel.id, rootID: inThread ? threadRoot?.id : nil)).map(\.id)))
        slashBusy = true; submittedSlashCommand = submitted; error = nil
        if inThread { replyDraft = "" } else { draft = "" }
        return submitted
    }
    /// The command belongs to the conversation it was typed in, even if another one is open by now.
    private func runSubmittedSlashCommand(_ submitted: NativeSubmittedSlashCommand) async {
        guard submittedSlashCommand == submitted, let api = client, case .server(let userID) = submitted.command.kind else { return }
        let epoch = submitted.accountGeneration
        defer { if epoch == accountGeneration { slashBusy = false } }
        do {
            let users = try await api.users(); try checkConversationSession(epoch)
            let list = try await api.channels(); try checkConversationSession(epoch)
            guard let channel = list.first(where: { $0.id == submitted.channelID }), !channel.encrypted, channel.is_closed != true, channel.is_joined != false,
                  (channel.hide_global_at ?? 0) == 0, liveStatus == .live, canRead(channel.id), pendingChannelClosures[channel.id] == nil,
                  channels.first(where: { $0.id == channel.id }).map({ readOnlyConversation($0) == nil }) == true else {
                throw ChatSlashFailure(uncertain: false, message: NativeLocalizedStrings.text("This conversation is not available, so the command was not run."))
            }
            let current = try ChatSlashCommand.catalogue(users: users, encrypted: false, customJitsi: serverPolicy.allowCustomJitsi == true)
            guard current.first(where: { $0.name == submitted.command.name })?.kind == submitted.command.kind else {
                returnSubmittedSlashCommand(NativeLocalizedStrings.text("This command is no longer available, so it was not run."))
                slashBusy = false
                // The window lists what can be used now, if the person is still at that text.
                let open = submitted.rootID == nil || threadRoot?.id == submitted.rootID
                if open, selection == submitted.channelID, (submitted.rootID == nil ? draft : replyDraft).utf8.elementsEqual(submitted.text.utf8) {
                    _ = try? await prepareSlashCommands(inThread: submitted.rootID != nil, fromComposer: true)
                }
                return
            }
            let result = try await dispatchSlashCommand(submitted.command, userID: userID, message: submitted.text, channelID: submitted.channelID, epoch: epoch) {
                submittedSlashCommand = nil
            }
            removeNotices(submitted.settles)
            noteSlashReply(.init(channelID: submitted.channelID, rootID: submitted.rootID, command: submitted.text, text: result.displayMessage))
        } catch {
            // A new connection has already returned the text.
            guard epoch == accountGeneration, submittedSlashCommand == submitted else { return }
            returnSubmittedSlashCommand(error is CancellationError ? NativeLocalizedStrings.text("The command was not run.") : error.localizedDescription)
        }
    }
    /// A command that did not succeed goes back to its composer, unless something newer is there.
    private func returnSubmittedSlashCommand(_ reason: String) {
        guard let submitted = submittedSlashCommand else { return }
        if ((submitted.rootID.map { threadDrafts[$0] } ?? drafts[submitted.channelID]) ?? "").isEmpty {
            if let rootID = submitted.rootID { threadDrafts[rootID] = submitted.text } else { drafts[submitted.channelID] = submitted.text }
            returnedComposerText.send(.init(channelID: submitted.channelID, rootID: submitted.rootID, length: submitted.text.utf16.count, before: ""))
        }
        submittedSlashCommand = nil
        noteSlashReply(.init(channelID: submitted.channelID, rootID: submitted.rootID, command: submitted.text, text: reason, failed: true))
    }
    /// A new connection can no longer receive the answer. A command that was sent keeps its saved record.
    private func interruptSubmittedSlashCommand() {
        guard let submitted = submittedSlashCommand else { return }
        let sent = uncertainSlashInvocations.contains(ChatSlashSyntax.invocationKey(channelID: submitted.channelID, command: submitted.command, message: submitted.text))
        returnSubmittedSlashCommand(NativeLocalizedStrings.text(sent ? "The command was sent, but its result is unknown. This is remembered across restarts. Check the conversation and integration before allowing another manual attempt; nothing will be repeated automatically." : "The command was not run."))
    }
    /// Opens the command review. Returns false when the composer text starts with a
    /// slash but names no command, such as a file path: the caller sends it as a message.
    @discardableResult func prepareSlashCommands(inThread: Bool = false, fromComposer: Bool = false) async throws -> Bool {
        guard canOpenSlashCommands(inThread: inThread), let channel = selectedChannel, let api = client else { throw ChatAPIError.connection }
        let epoch = accountGeneration, rootID = inThread ? threadRoot?.id : nil, text = inThread ? replyDraft : draft
        slashBusy = true
        defer { if epoch == accountGeneration { slashBusy = false } }
        let users = try await api.users(); try checkConversationSession(epoch)
        let list = try await api.channels(); try checkConversationSession(epoch)
        let members = try await api.members(channelID: channel.id); try checkConversationSession(epoch)
        guard let fresh = list.first(where: { $0.id == channel.id }), fresh.is_closed != true, fresh.is_joined != false, (fresh.hide_global_at ?? 0) == 0,
              fresh.type == channel.type, fresh.encrypted == channel.encrypted, fresh.channel_key_enc == channel.channel_key_enc,
              !members.isEmpty, Set(members).count == members.count else { throw ChatAPIError.invalidResponse }
        let commands = try ChatSlashCommand.catalogue(users: users, encrypted: channel.encrypted, customJitsi: serverPolicy.allowCustomJitsi == true)
        // A command offered here a moment ago is not a message, so its text is reviewed even if it has just gone.
        if fromComposer, let name = ChatSlashSyntax.name(text), !commands.contains(where: { $0.name == name }), !availableSlashCommands.contains(where: { $0.name == name }) {
            // The caller sends the current draft, so it must still be the text checked here.
            guard epoch == accountGeneration, selection == channel.id, canRead(channel.id), !inThread || threadRoot?.id == rootID,
                  (inThread ? replyDraft : draft).utf8.elementsEqual(text.utf8) else { throw CancellationError() }
            return false
        }
        var request = NativeSlashCommandRequest(channel: fresh, rootID: rootID, memberIDs: Set(members), commands: commands,
                                              initialText: fromComposer ? text : "/", originText: fromComposer ? text : nil, accountGeneration: epoch)
        guard slashContextCurrent(request), !fromComposer || (inThread ? replyDraft : draft).utf8.elementsEqual(text.utf8) else { throw CancellationError() }
        if fromComposer, ChatSlashSyntax.isComplete(text) {
            switch commands.first(where: { $0.name == ChatSlashSyntax.name(text) })?.kind {
            case .nickname?: request.editor = ChatSlashSyntax.nickname(text).map { .nickname($0) }
            case .photo? where ChatSlashSyntax.isBare(text): request.editor = .photo
            default: break
            }
        }
        slashCommandRequest = request
        if request.editor == .photo { beginSlashPhoto(request) }
        return true
    }
    func dismissSlashCommands(ifCurrent id: UUID? = nil) {
        if id == nil || slashCommandRequest?.id == id { slashCommandRequest = nil }
    }
    private func clearUnchangedSlashDraft(_ request: NativeSlashCommandRequest) {
        // A confirmed dispatch still belongs to its original draft if its review has closed.
        guard request.accountGeneration == accountGeneration,
              slashCommandRequest == nil || slashCommandRequest?.id == request.id else { return }
        if let origin = request.originText {
            clearComposerDraft(ifUnchanged: origin, channelID: request.channel.id, rootID: request.rootID)
        }
    }
    func finishSlashNickname(_ request: NativeSlashCommandRequest) {
        guard slashCommandRequest?.id == request.id else { return }
        clearUnchangedSlashDraft(request)
        dismissSlashCommands(ifCurrent: request.id)
    }
    /// The photo editor saves separately, so opening it already completes the command.
    func beginSlashPhoto(_ request: NativeSlashCommandRequest) {
        guard slashCommandRequest?.id == request.id else { return }
        clearUnchangedSlashDraft(request)
    }
    func executeSlashCommand(_ request: NativeSlashCommandRequest, command: ChatSlashCommand, message: String) async throws -> ChatSlashResult {
        guard !slashBusy, slashCommandRequest?.id == request.id, slashContextCurrent(request), canInteract,
              request.commands.contains(command), ChatSlashSyntax.name(message) == command.name, ChatMessageText.isAllowed(message), let api = client else { throw ChatAPIError.connection }
        if command.kind == .help {
            guard openHelpPage(MenuBuilder.helpPage) else { throw ChatTransferError(interfaceKey: "Chat Help could not be opened.") }
            clearUnchangedSlashDraft(request); return .init(message: "Chat Help is open in your browser.")
        }
        if command.kind == .photo { throw ChatTransferError(interfaceKey: "Use the profile photo editor to change your photo.") }
        guard case .server(let userID) = command.kind else { throw ChatTransferError(interfaceKey: "Use the display-name editor to save /nickname changes.") }
        guard slashRecoveryError == nil else { throw ChatTransferError(message:slashRecoveryError!) }
        let key = ChatSlashSyntax.invocationKey(channelID: request.channel.id, command: command, message: message)
        guard !uncertainSlashInvocations.contains(key) else { throw ChatSlashFailure(uncertain: true, message: NativeLocalizedStrings.text("The result of this command is still unknown. Check the conversation and integration before attempting it again. This request will not be repeated.")) }
        let epoch = accountGeneration; slashBusy = true
        defer { if epoch == accountGeneration { slashBusy = false } }
        do {
            let users = try await api.users(); try checkConversationSession(epoch)
            let current = try ChatSlashCommand.catalogue(users: users, encrypted: request.channel.encrypted, customJitsi: serverPolicy.allowCustomJitsi == true)
            let list = try await api.channels(); try checkConversationSession(epoch)
            let members = try await api.members(channelID: request.channel.id); try checkConversationSession(epoch)
            guard current.contains(command), let channel = list.first(where: { $0.id == request.channel.id }),
                  channel.type == request.channel.type, channel.encrypted == request.channel.encrypted, channel.channel_key_enc == request.channel.channel_key_enc,
                  channel.is_closed != true, channel.is_joined != false, (channel.hide_global_at ?? 0) == 0, Set(members) == request.memberIDs, members.count == request.memberIDs.count,
                  canInteract, slashContextCurrent(request), slashCommandRequest?.id == request.id else { throw ChatSlashFailure(uncertain: false, message: NativeLocalizedStrings.text("The command, conversation or its members changed. Reopen commands and review the destination again.")) }
        } catch {
            guard epoch == accountGeneration else { throw CancellationError() }
            throw error
        }
        let result = try await dispatchSlashCommand(command, userID: userID, message: message, channelID: request.channel.id, epoch: epoch) {
            clearUnchangedSlashDraft(request)
        }
        noteSlashReply(.init(channelID: request.channel.id, rootID: request.rootID, command: message, text: result.displayMessage))
        return result
    }
    /// The single request for a command. Its record is saved first, and stays while the result is unknown.
    private func dispatchSlashCommand(_ command: ChatSlashCommand, userID: Int64, message: String, channelID: Int64, epoch: Int,
                                      acknowledged: () -> Void) async throws -> ChatSlashResult {
        guard let api = client else { throw ChatAPIError.connection }
        let key = ChatSlashSyntax.invocationKey(channelID: channelID, command: command, message: message)
        var dispatched = false
        var saved:ChatSlashActionIntent?
        let receiptScope = slashActionJournal.accountScope
        do {
            let receipt = try ChatSlashActionIntent(channelID:channelID,command:command,message:message)
            do { try slashActionJournal.remember(receipt) }
            catch { slashRecoveryError = NativeLocalizedStrings.text("The command was not sent because its recovery record could not be saved. Resolve the storage problem and refresh saved command state.");throw error }
            saved = receipt;pendingSlashInvocations[key] = receipt;uncertainSlashInvocations.insert(key)
            try checkConversationSession(epoch)
            let response = try await Self.dispatching(&dispatched) { try await api.executeSlashCommand(channelID: channelID, userID: userID, message: message) }
            guard epoch == accountGeneration else { throw CancellationError() }
            // A valid server acknowledgement remains success even if local cleanup fails.
            // Consume only the unchanged origin draft; retain the receipt/error to block replay.
            acknowledged()
            do { try slashActionJournal.remove(receipt) }
            catch {
                slashRecoveryError = NativeLocalizedStrings.text("The command was acknowledged, but its recovery record could not be updated. Refresh saved command state after resolving the storage problem; do not repeat it automatically.")
                return response
            }
            pendingSlashInvocations.removeValue(forKey:key);uncertainSlashInvocations.remove(key)
            return response
        } catch {
            if dispatched { ChatLog.unconfirmed(error) }
            if !dispatched,let saved {
                do {
                    try slashActionJournal.removeUndispatched(saved,originalScope:receiptScope)
                    if epoch == accountGeneration { pendingSlashInvocations.removeValue(forKey:key);uncertainSlashInvocations.remove(key) }
                } catch { if epoch == accountGeneration { slashRecoveryError = NativeLocalizedStrings.text("Saved command state could not be updated. Resolve the storage problem and refresh saved command state before running integration commands.") } }
            }
            guard epoch == accountGeneration else { throw CancellationError() }
            if dispatched, uncertainSlashInvocations.contains(key), case ChatAPIError.server(701) = error {
                // The integration may still have acted on the command, so keep its saved record.
                throw ChatSlashFailure(uncertain: true, message: slashRecoveryError ?? NativeLocalizedStrings.text("The integration’s server did not respond, so the result of this command is unknown. This is remembered across restarts. Check the conversation and integration before allowing another manual attempt; nothing will be repeated automatically."))
            }
            if !dispatched, let refusal = error as? ChatAPIError, refusal.isDefiniteRefusal { throw ChatSlashFailure(uncertain: false, message: refusal.message()) }
            if dispatched, uncertainSlashInvocations.contains(key) { throw ChatSlashFailure(uncertain: true, message: slashRecoveryError ?? NativeLocalizedStrings.text("The command was sent, but its result is unknown. This is remembered across restarts. Check the conversation and integration before allowing another manual attempt; nothing will be repeated automatically.")) }
            throw error
        }
    }
}


extension NativeChatPreviewModel {
    private func publishWebhookRecovery(_ records:[ChatWebhookActionIntent]) {
        pendingWebhookActions = Dictionary(uniqueKeysWithValues:records.map { ($0.id,$0) })
        uncertainWebhookIDs = Set(records.compactMap(\.webhookID))
        uncertainWebhookCreates = Set(records.filter { $0.operation == .create }.map(\.kind))
        uncertainWebhookRotations = Dictionary(uniqueKeysWithValues:records.compactMap { record in
            guard record.operation == .rotate,let id = record.webhookID,let fingerprint = record.previousTokenFingerprint else { return nil }
            return (id,fingerprint)
        })
    }
    private func restoreWebhookRecovery(scope:String?) {
        webhookRecoveryScope = scope;publishWebhookRecovery([])
        guard let scope else { webhookRecoveryError = NativeLocalizedStrings.text("The account could not be identified for integration recovery. Changes are disabled.");return }
        do { publishWebhookRecovery(try webhookActionJournal.activate(scope:scope));webhookRecoveryError = nil }
        catch { webhookRecoveryError = NativeLocalizedStrings.text("Saved integration actions could not be loaded. Changes are disabled. Keep the recovery file and refresh saved action state after resolving the storage problem.") }
    }
    func refreshWebhookRecovery() throws {
        guard connected,!webhookBusy else { throw ChatAPIError.connection }
        restoreWebhookRecovery(scope:webhookRecoveryScope)
        if let failure = webhookRecoveryError { throw ChatTransferError(message:failure) }
    }
    private func rememberWebhookAction(_ record:ChatWebhookActionIntent) throws {
        guard webhookRecoveryError == nil,let scope = webhookRecoveryScope,webhookActionJournal.accountScope == scope else { throw ChatTransferError(message:webhookRecoveryError ?? NativeLocalizedStrings.text("Refresh saved integration action state before making changes.")) }
        do { try webhookActionJournal.remember(record) }
        catch { webhookRecoveryError = NativeLocalizedStrings.text("The integration action was not sent because its recovery record could not be saved or another action is pending. Refresh saved action state before trying again.");throw error }
        publishWebhookRecovery(Array(pendingWebhookActions.values) + [record])
    }
    private func acquireWebhookActionLease(_ record:ChatWebhookActionIntent) throws -> ChatAccountActionLease {
        do { return try webhookActionJournal.acquireActionLease(for:record) }
        catch {
            restoreWebhookRecovery(scope:webhookRecoveryScope)
            throw ChatWebhookFailure(uncertain:true,message:webhookRecoveryError ?? NativeLocalizedStrings.text("This integration action is pending or still running in another copy of the app. No new action was sent. Let it finish, then refresh and review its outcome."))
        }
    }
    @discardableResult private func finishWebhookAction(_ record:ChatWebhookActionIntent)->Bool {
        do { try webhookActionJournal.remove(record) }
        catch { webhookRecoveryError = NativeLocalizedStrings.text("The server was checked, but saved integration action state could not be updated. Do not repeat the action; refresh saved action state after resolving the storage problem.");return false }
        if pendingWebhookActions[record.id] == record { pendingWebhookActions[record.id] = nil }
        publishWebhookRecovery(Array(pendingWebhookActions.values));return true
    }
    private func cancelUndispatchedWebhookAction(_ record:ChatWebhookActionIntent,scope:String?,epoch:Int) {
        do {
            try webhookActionJournal.removeUndispatched(record,originalScope:scope)
            if accountGeneration == epoch,pendingWebhookActions[record.id] == record {
                pendingWebhookActions[record.id] = nil;publishWebhookRecovery(Array(pendingWebhookActions.values))
            }
        } catch { if accountGeneration == epoch { webhookRecoveryError = NativeLocalizedStrings.text("Saved integration action state could not be updated. Refresh saved action state before another change.") } }
    }
    /// Explicit local acknowledgement after a fresh catalogue read. It never
    /// sends, recreates, rotates or removes the old integration operation.
    func acknowledgeWebhookOutcome(_ record:ChatWebhookActionIntent) async throws -> ChatWebhookCatalogue {
        guard connected,!webhookBusy else { throw ChatAPIError.connection }
        restoreWebhookRecovery(scope:webhookRecoveryScope)
        guard webhookRecoveryError == nil,pendingWebhookActions[record.id] == record else { throw ChatAPIError.connection }
        let lease = try acquireWebhookActionLease(record);defer { lease.release() }
        let epoch = accountGeneration;webhookBusy = true
        defer { if accountGeneration == epoch { webhookBusy = false } }
        let catalogue = try await webhookCatalogue();try checkConversationSession(epoch)
        guard finishWebhookAction(record) else { throw ChatTransferError(message:webhookRecoveryError ?? NativeLocalizedStrings.text("Could not update saved action state.")) }
        return catalogue
    }
    private func webhookCatalogue() async throws -> ChatWebhookCatalogue {
        guard connected, let api = client, let owner = currentUserID else { throw ChatAPIError.connection }
        let epoch = accountGeneration
        let acl = try await api.channelPermissions(); try checkConversationSession(epoch)
        guard acl.allows("webhook_read") || acl.allows("webhook_create") else { throw ChatTransferError(interfaceKey: "Your account cannot manage integrations.") }
        let entries = try await api.webhookSummaries(); try checkConversationSession(epoch)
        let joined = try await api.channels(); try checkConversationSession(epoch)
        let unjoined = try await api.unjoinedChannels(); try checkConversationSession(epoch)
        var unique = Dictionary(uniqueKeysWithValues: joined.map { ($0.id, $0) })
        for channel in unjoined where unique[channel.id] == nil { unique[channel.id] = channel }
        return .init(entries: entries.filter { !$0.isDeleted && !$0.appManaged }, channels: unique.values.filter(\.webhookEligible).sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }, ownerID: owner, canCreate: acl.allows("webhook_create"),
                     commands: Dictionary(uniqueKeysWithValues: entries.filter { !$0.isDeleted }.compactMap { entry in entry.command.map { (entry.id, $0) } }), accountGeneration: epoch, knownChannels: unique)
    }
    private func ownedWebhook(_ id: Int64, kind: ChatWebhookKind) async throws -> ChatWebhookSnapshot {
        let catalogue = try await webhookCatalogue()
        guard catalogue.entries.contains(where: { $0.id == id && $0.kind == kind && $0.editable(by: catalogue.ownerID) }), let api = client else { throw ChatTransferError(interfaceKey: "This integration is no longer editable by your account. Refresh the list.") }
        let detail = try await api.webhookDetail(kind: kind, id: id); try checkConversationSession(catalogue.accountGeneration)
        guard detail.user_id == id, detail.creator_id == nil || detail.creator_id == catalogue.ownerID, detail.bot_type == nil || detail.bot_type == kind.rawValue else { throw ChatAPIError.invalidResponse }
        return .init(detail: detail, kind: kind, catalogue: catalogue)
    }
    private func savedWebhook(_ id: Int64, kind: ChatWebhookKind, as draft: ChatWebhookDraft, token: ChatWebhookSecret?) async throws -> ChatWebhookSnapshot {
        try await ChatConfirmation.settled {
            let result = try await ownedWebhook(id, kind: kind)
            guard draft.matches(result.detail, kind: kind), result.detail.token == token else { throw ChatAPIError.invalidResponse }
            return result
        }
    }
    /// Read-only extras for the integrations window. An empty list hides the section.
    func loadIntegratedApps() async -> [ChatIntegratedApp] {
        guard connected, let api = client else { return [] }
        let expected = connectionGeneration
        guard let apps = try? await api.integratedApps(), (try? checkConversationSession(expected)) != nil else { return [] }
        return apps
    }
    func integratedAppIcon(_ app: ChatIntegratedApp) async -> Data? {
        guard connected, let api = client else { return nil }
        let expected = connectionGeneration
        guard let data = try? await api.integratedAppIcon(app.app_id), (try? checkConversationSession(expected)) != nil else { return nil }
        return data
    }
    func loadWebhooks() async throws -> ChatWebhookCatalogue {
        guard !webhookBusy else { throw ChatAPIError.connection };restoreWebhookRecovery(scope:webhookRecoveryScope)
        webhookBusy = true; let epoch = accountGeneration
        defer { if epoch == accountGeneration { webhookBusy = false } }
        var catalogue = try await webhookCatalogue()
        if webhookRecoveryError == nil {
            for record in Array(pendingWebhookActions.values) where record.operation == .remove {
                guard let lease = try? webhookActionJournal.acquireActionLease(for:record) else { continue }
                defer { lease.release() }
                catalogue = try await webhookCatalogue()
                if let id = record.webhookID,!catalogue.entries.contains(where:{ $0.id == id }) { _ = finishWebhookAction(record) }
            }
        }
        return catalogue
    }
    func loadWebhook(_ id: Int64, kind: ChatWebhookKind) async throws -> ChatWebhookSnapshot {
        guard !webhookBusy else { throw ChatAPIError.connection };restoreWebhookRecovery(scope:webhookRecoveryScope)
        webhookBusy = true; let epoch = accountGeneration
        defer { if epoch == accountGeneration { webhookBusy = false } }
        var result = try await ownedWebhook(id, kind: kind)
        if webhookRecoveryError == nil {
            for record in Array(pendingWebhookActions.values) where record.webhookID == id && record.kind == kind {
                guard let lease = try? webhookActionJournal.acquireActionLease(for:record) else { continue }
                defer { lease.release() }
                result = try await ownedWebhook(id,kind:kind)
                switch record.operation {
                case .rotate:
                    if let fingerprint = result.detail.token?.fingerprint,fingerprint != record.previousTokenFingerprint { _ = finishWebhookAction(record) }
                case .create:
                    if result.detail.is_disabled { _ = finishWebhookAction(record) }
                case .edit,.remove: _ = finishWebhookAction(record)
                }
            }
        }
        return result
    }
    var connectedThroughQuickConnect: Bool { connected && account?.serverIdentity != nil }
    /// The relay shows a certificate for another name, which a browser does not accept.
    var connectedThroughRelay: Bool { connected && account?.session.tlsServerName != nil }
    func webhookIncomingURL(_ snapshot: ChatWebhookSnapshot) throws -> String {
        guard snapshot.kind.externalMethod != nil, snapshot.catalogue.accountGeneration == accountGeneration, !uncertainWebhookIDs.contains(snapshot.detail.user_id), let token = snapshot.detail.token, let api = client else { throw ChatAPIError.connection }
        return try api.incomingWebhookURL(token: token, kind: snapshot.kind).absoluteString
    }
    func saveWebhook(_ draft: ChatWebhookDraft, original: ChatWebhookSnapshot) async throws -> ChatWebhookSnapshot {
        let id = original.detail.user_id, epoch = accountGeneration
        guard webhookRecoveryError == nil,!webhookBusy, !uncertainWebhookIDs.contains(id), original.catalogue.accountGeneration == epoch, let api = client else { throw ChatAPIError.connection }
        webhookBusy = true; defer { if epoch == accountGeneration { webhookBusy = false } }
        var dispatched = false, changed = false, turnedOff = false
        var saved:ChatWebhookActionIntent?
        let receiptScope = webhookActionJournal.accountScope
        do {
            var fresh = try await ownedWebhook(id, kind: original.kind)
            guard fresh.detail.sameConfiguration(as: original.detail) else { throw ChatTransferError(interfaceKey: "The integration changed in another client. Refresh before saving.") }
            let draft = draft.normalized; try draft.validate(kind: original.kind, channels: fresh.catalogue.channels, commands: fresh.otherCommands, original: fresh.detail)
            let record = try ChatWebhookActionIntent(operation:.edit,kind:original.kind,webhookID:id)
            let lease = try acquireWebhookActionLease(record);defer { lease.release() }
            try rememberWebhookAction(record);saved = record
            try checkConversationSession(epoch)
            var expected = ChatWebhookDraft(fresh.detail)
            let originalToken = fresh.detail.token
            let changesConfig = !draft.detailsMatch(fresh.detail, kind: original.kind) || draft.nickname != fresh.detail.nickname
            if !fresh.detail.is_disabled && (changesConfig || !draft.enabled) {
                try await Self.dispatching(&dispatched) { try await api.setWebhookEnabled(id: id, enabled: false) }; try checkConversationSession(epoch)
                changed = true; turnedOff = true
                expected.enabled = false
                fresh = try await savedWebhook(id, kind: original.kind, as: expected, token: originalToken)
            }
            if !draft.detailsMatch(fresh.detail, kind: original.kind) {
                try await Self.dispatching(&dispatched) { try await api.setWebhookDetails(id: id, kind: original.kind, draft: draft) }; try checkConversationSession(epoch)
                changed = true
                expected.takeDetails(from: draft)
                fresh = try await savedWebhook(id, kind: original.kind, as: expected, token: originalToken)
            }
            if draft.nickname != fresh.detail.nickname {
                try await Self.dispatching(&dispatched) { try await api.setWebhookName(id: id, name: draft.nickname) }; try checkConversationSession(epoch)
                changed = true
                expected.nickname = draft.nickname
                fresh = try await savedWebhook(id, kind: original.kind, as: expected, token: originalToken)
            }
            if draft.enabled && fresh.detail.is_disabled {
                try draft.validate(kind: original.kind, channels: fresh.catalogue.channels, commands: fresh.otherCommands)
                turnedOff = false
                try await Self.dispatching(&dispatched) { try await api.setWebhookEnabled(id: id, enabled: true) }; try checkConversationSession(epoch)
            }
            let result = try await savedWebhook(id, kind: original.kind, as: draft, token: originalToken)
            _ = finishWebhookAction(record)
            return result
        } catch {
            if dispatched { ChatLog.unconfirmed(error) }
            if !dispatched,changed,let saved {
                // An earlier step of this save was carried out. Undo the switching off, and show what the server has now.
                dispatched = true
                if epoch == accountGeneration,let current = try? await webhookAfterRefusal(id,kind:original.kind,turnOn:turnedOff && draft.enabled,using:api,epoch:epoch),finishWebhookAction(saved) {
                    let reason = ChatWebhookFailure.refusal(error) ?? error.localizedDescription
                    let off = current.detail.is_disabled && draft.enabled && !original.detail.is_disabled ? NativeLocalizedStrings.text("The integration is turned off now.") : nil
                    throw ChatWebhookFailure(uncertain: false, message: [reason, off].compactMap { $0 }.joined(separator: " "), current: current)
                }
            }
            if !dispatched,let saved { cancelUndispatchedWebhookAction(saved,scope:receiptScope,epoch:epoch) }
            guard epoch == accountGeneration else { throw CancellationError() }
            if !dispatched,let reason = ChatWebhookFailure.refusal(error) { throw ChatWebhookFailure(uncertain: false, message: reason) }
            if dispatched { 
                let unknown = NativeLocalizedStrings.text("The integration may have changed. Refresh to inspect its current settings before another action; it may remain disabled.")
                throw ChatWebhookFailure(uncertain: true, message: [ChatWebhookFailure.refusal(error), unknown].compactMap { $0 }.joined(separator: " "))
            }
            throw error
        }
    }
    private func webhookAfterRefusal(_ id: Int64, kind: ChatWebhookKind, turnOn: Bool, using api: ChatAPIClient, epoch: Int) async throws -> ChatWebhookSnapshot {
        try checkConversationSession(epoch)
        guard turnOn else { return try await ownedWebhook(id, kind: kind) }
        do { try await api.setWebhookEnabled(id: id, enabled: true) }
        catch let refusal as ChatAPIError where refusal.isDefiniteRefusal { } // It stays off, which the read below shows.
        try checkConversationSession(epoch)
        return try await ownedWebhook(id, kind: kind)
    }
    func createWebhook(kind: ChatWebhookKind, original: ChatWebhookCatalogue) async throws -> ChatWebhookSnapshot {
        guard webhookRecoveryError == nil,!webhookBusy,!uncertainWebhookCreates.contains(kind),original.accountGeneration == accountGeneration,let api = client else { throw ChatAPIError.connection }
        let epoch = accountGeneration;webhookBusy = true
        defer { if epoch == accountGeneration { webhookBusy = false } }
        let fresh = try await webhookCatalogue()
        guard fresh.canCreate else { throw ChatTransferError(interfaceKey:"Your account cannot create integrations.") }
        var receipt = try ChatWebhookActionIntent(operation:.create,kind:kind)
        let lease = try acquireWebhookActionLease(receipt);defer { lease.release() }
        var targetLease:ChatAccountActionLease?;defer { targetLease?.release() }
        let scope = webhookActionJournal.accountScope
        try rememberWebhookAction(receipt)
        var dispatched = false
        do {
            try checkConversationSession(epoch)
            let created = try await Self.dispatching(&dispatched) { try await api.createWebhook(kind:kind) }
            guard !fresh.entries.contains(where:{ $0.id == created }) else { throw ChatAPIError.invalidResponse }
            let known = try receipt.withCreatedID(created)
            do { try webhookActionJournal.replaceInScope(receipt,with:known,originalScope:scope) }
            catch { if epoch == accountGeneration { webhookRecoveryError = NativeLocalizedStrings.text("The integration was created, but its saved recovery checkpoint could not be updated. Inspect the integration list; do not create a replacement.") };throw error }
            receipt = known
            if epoch == accountGeneration { pendingWebhookActions[receipt.id] = receipt;publishWebhookRecovery(Array(pendingWebhookActions.values)) }
            try checkConversationSession(epoch)
            targetLease = try webhookActionJournal.acquireActionLease(keys:["webhook:\(created)"])
            let result = try await ChatConfirmation.settled { try await ownedWebhook(created,kind:kind) }
            if !result.detail.is_disabled { try await api.setWebhookEnabled(id:created,enabled:false);try checkConversationSession(epoch) }
            let disabled = try await ChatConfirmation.settled(after:dispatched) {
                let disabled = try await ownedWebhook(created,kind:kind)
                guard disabled.detail.is_disabled else { throw ChatAPIError.invalidResponse }
                return disabled
            }
            _ = finishWebhookAction(receipt);return disabled
        } catch {
            if dispatched { ChatLog.unconfirmed(error) }
            if !dispatched { cancelUndispatchedWebhookAction(receipt,scope:scope,epoch:epoch) }
            guard epoch == accountGeneration else { throw CancellationError() }
            if !dispatched { throw ChatWebhookFailure.refusal(error).map { ChatWebhookFailure(uncertain: false, message: $0) } ?? error }
            throw ChatWebhookFailure(uncertain:true,message:receipt.webhookID.map { NativeLocalizedStrings.integer("Integration %lld was created but setup is unconfirmed. Refresh and inspect it; do not create a replacement.",$0) } ?? NativeLocalizedStrings.text("Creation could not be confirmed. This is remembered across restarts. Inspect integrations before allowing another attempt."))
        }
    }
    func webhookPhoto(_ snapshot: ChatWebhookSnapshot) async -> Data? {
        let epoch = accountGeneration, version = snapshot.photoVersion
        guard connected, version > 0, snapshot.catalogue.accountGeneration == epoch, let api = client,
              let data = try? await api.avatarData(userID: snapshot.detail.user_id, size: .large, version: version),
              epoch == accountGeneration, NativeAvatarStore.decode(data, maximumPixelSize: 512) != nil else { return nil }
        return data
    }
    func saveWebhookPhoto(_ png: Data, original: ChatWebhookSnapshot) async throws -> ChatWebhookSnapshot {
        guard let image = NativeAvatarStore.decode(png, maximumPixelSize: 512), image.size.width == 256, image.size.height == 256 else { throw ChatAPIError.invalidResponse }
        return try await changeWebhookPhoto(original) { try await $0.uploadWebhookPhoto(png, id: $1) }
    }
    func saveWebhookEmojiPhoto(_ emoji: ChatReactionKind, original: ChatWebhookSnapshot) async throws -> ChatWebhookSnapshot {
        try await changeWebhookPhoto(original) { try await $0.setWebhookEmojiPhoto(emoji, id: $1) }
    }
    private func changeWebhookPhoto(_ original: ChatWebhookSnapshot, send: (ChatAPIClient, Int64) async throws -> Void) async throws -> ChatWebhookSnapshot {
        let id = original.detail.user_id, epoch = accountGeneration
        guard webhookRecoveryError == nil, !webhookBusy, !uncertainWebhookIDs.contains(id), original.catalogue.accountGeneration == epoch, let api = client else { throw ChatAPIError.connection }
        webhookBusy = true; defer { if epoch == accountGeneration { webhookBusy = false } }
        let fresh = try await ownedWebhook(id, kind: original.kind)
        guard fresh.detail.sameConfiguration(as: original.detail), fresh.photoVersion == original.photoVersion else { throw ChatTransferError(interfaceKey: "The integration changed in another client. Refresh before saving.") }
        let record = try ChatWebhookActionIntent(operation: .edit, kind: original.kind, webhookID: id)
        let lease = try acquireWebhookActionLease(record); defer { lease.release() }
        let scope = webhookActionJournal.accountScope
        try rememberWebhookAction(record)
        var dispatched = false
        do {
            try checkConversationSession(epoch)
            try await Self.dispatching(&dispatched) { try await send(api, id) }; try checkConversationSession(epoch)
            let result = try await ChatConfirmation.settled(after:dispatched) {
                let result = try await ownedWebhook(id, kind: original.kind)
                guard result.photoVersion > 0, result.photoVersion != fresh.photoVersion, result.detail.sameConfiguration(as: fresh.detail) else { throw ChatAPIError.invalidResponse }
                return result
            }
            _ = finishWebhookAction(record); return result
        } catch {
            if dispatched { ChatLog.unconfirmed(error) }
            if !dispatched { cancelUndispatchedWebhookAction(record, scope: scope, epoch: epoch) }
            guard epoch == accountGeneration else { throw CancellationError() }
            if !dispatched { throw error }
            throw ChatWebhookFailure(uncertain: true, message: NativeLocalizedStrings.text("The photo change could not be confirmed. Refresh to see the integration's current photo."))
        }
    }
    func rotateWebhook(_ original: ChatWebhookSnapshot) async throws -> ChatWebhookSnapshot {
        let id = original.detail.user_id, epoch = accountGeneration
        guard webhookRecoveryError == nil,!webhookBusy, !uncertainWebhookIDs.contains(id), original.catalogue.accountGeneration == epoch, let api = client else { throw ChatAPIError.connection }
        webhookBusy = true; defer { if epoch == accountGeneration { webhookBusy = false } }
        let fresh = try await ownedWebhook(id, kind: original.kind)
        guard fresh.detail.sameConfiguration(as: original.detail), let old = fresh.detail.token else { throw ChatTransferError(interfaceKey: "Refresh the integration before replacing its token.") }
        let record = try ChatWebhookActionIntent(operation:.rotate,kind:original.kind,webhookID:id,previousTokenFingerprint:old.fingerprint)
        let lease = try acquireWebhookActionLease(record);defer { lease.release() }
        let scope = webhookActionJournal.accountScope
        try rememberWebhookAction(record)
        var dispatched = false
        do {
            try checkConversationSession(epoch)
            let token = try await Self.dispatching(&dispatched) { try await api.rotateWebhookToken(id: id) }; try checkConversationSession(epoch)
            let result = try await ChatConfirmation.settled(after:dispatched) {
                let result = try await ownedWebhook(id, kind: original.kind)
                guard result.detail.token == token, token != old, result.detail.sameConfiguration(as: fresh.detail, includeToken: false) else { throw ChatAPIError.invalidResponse }
                return result
            }
            _ = finishWebhookAction(record);return result
        } catch { if dispatched { ChatLog.unconfirmed(error) };if !dispatched { cancelUndispatchedWebhookAction(record,scope:scope,epoch:epoch) };guard epoch == accountGeneration else { throw CancellationError() };if !dispatched { throw error };throw ChatWebhookFailure(uncertain: true, message: NativeLocalizedStrings.text("Token replacement could not be confirmed. Refresh to check for a new token. Do not repeat the replacement.")) }
    }
    func removeWebhook(_ original: ChatWebhookSnapshot) async throws -> ChatWebhookCatalogue {
        let id = original.detail.user_id, epoch = accountGeneration
        guard webhookRecoveryError == nil,!webhookBusy, !uncertainWebhookIDs.contains(id), original.catalogue.accountGeneration == epoch, let api = client else { throw ChatAPIError.connection }
        webhookBusy = true; defer { if epoch == accountGeneration { webhookBusy = false } }
        let fresh = try await ownedWebhook(id, kind: original.kind)
        guard fresh.detail.sameConfiguration(as: original.detail) else { throw ChatTransferError(interfaceKey: "Refresh before removing this integration; it changed in another client.") }
        let record = try ChatWebhookActionIntent(operation:.remove,kind:original.kind,webhookID:id)
        let lease = try acquireWebhookActionLease(record);defer { lease.release() }
        let scope = webhookActionJournal.accountScope
        try rememberWebhookAction(record)
        var dispatched = false
        do {
            try checkConversationSession(epoch)
            try await Self.dispatching(&dispatched) { try await api.removeWebhook(id: id) }; try checkConversationSession(epoch)
            let result = try await ChatConfirmation.settled(after:dispatched) {
                let result = try await webhookCatalogue()
                guard !result.entries.contains(where: { $0.id == id }) else { throw ChatAPIError.invalidResponse }
                return result
            }
            _ = finishWebhookAction(record);return result
        } catch { if dispatched { ChatLog.unconfirmed(error) };if !dispatched { cancelUndispatchedWebhookAction(record,scope:scope,epoch:epoch) };guard epoch == accountGeneration else { throw CancellationError() };if !dispatched { throw error };throw ChatWebhookFailure(uncertain: true, message: NativeLocalizedStrings.text("Removal could not be confirmed. Refresh the list to check whether the integration remains.")) }
    }
}


extension NativeChatPreviewModel {
    private var selectedBotInteractionBlocked: Bool {
        guard let channel = selectedChannel, channel.type == "chatbot", let bot = channel.creator_id else { return false }
        return blockedBotIDs.contains(bot) || pendingBotSubscriptions[bot] != nil || botSubscriptionRecoveryError != nil
    }
    private func resetBotSubscriptionState() {
        botSubscriptionJournal.deactivate(); botBrowserBusy = false; blockedBotIDs = []; pendingBotSubscriptions = [:]; botSubscriptionRecoveryError = nil
    }
    private func restoreBotSubscriptions(scope: String?) {
        guard let scope else { botSubscriptionRecoveryError = NativeLocalizedStrings.text("The account could not be identified for bot subscription recovery."); return }
        do { pendingBotSubscriptions = Dictionary(uniqueKeysWithValues: try botSubscriptionJournal.activate(scope: scope).map { ($0.botID, $0) }); botSubscriptionRecoveryError = nil }
        catch { botSubscriptionRecoveryError = NativeLocalizedStrings.text("Saved bot operations could not be loaded. Bot changes are disabled; keep the recovery file and reconnect after resolving the storage problem.") }
    }
    private func botCatalogue() async throws -> ChatBotCatalogue {
        guard connected, let api = client, let owner = currentUserID else { throw ChatAPIError.connection }
        let epoch = accountGeneration
        let users = try await api.chatbotSummaries(); try checkConversationSession(epoch)
        let joined = try await api.channels(); try checkConversationSession(epoch)
        let other = try await api.unjoinedChannels(); try checkConversationSession(epoch)
        let blocked = try await api.blockedChatbotIDs(); try checkConversationSession(epoch)
        let entries = try ChatBotCatalogue.entries(users: users, channels: joined + other.filter { $0.type == "chatbot" }, blockedIDs: blocked)
        return .init(entries: entries, joinedChannels: joined, blockedIDs: blocked, ownerID: owner, accountGeneration: epoch)
    }
    private func checkNotificationBot(_ channel: ChatChannel, for destination: ChatNotificationDestination, using api: ChatAPIClient) async throws -> Bool {
        guard let bot = channel.creator_id, bot > 1, let owner = currentUserID, !channel.encrypted,
              pendingBotSubscriptions[bot] == nil, botSubscriptionRecoveryError == nil else { return false }
        let epoch = accountGeneration
        let blocked = try await api.blockedChatbotIDs()
        try Task.checkCancellation()
        try checkConversationSession(epoch)
        guard notificationRouting.pending == destination else { throw CancellationError() }
        blockedBotIDs = blocked
        guard !blocked.contains(bot) else { return false }
        return try await botHasSingleOwner(channel, owner: owner, epoch: epoch)
    }

    private func botHasSingleOwner(_ channel: ChatChannel, owner: Int64, epoch: Int) async throws -> Bool {
        guard channel.type == "chatbot", !channel.encrypted, let api = client else { throw ChatAPIError.invalidResponse }
        let members = try await api.members(channelID: channel.id); try checkConversationSession(epoch)
        return members == [owner]
    }

    private func validateBotMembership(_ channel: ChatChannel, owner: Int64, epoch: Int) async throws {
        guard try await botHasSingleOwner(channel, owner: owner, epoch: epoch) else {
            throw ChatTransferError(interfaceKey: "This bot conversation does not belong exclusively to your account. No further action was taken.")
        }
    }
    private func publishBotCatalogue(_ catalogue: ChatBotCatalogue) {
        blockedBotIDs = catalogue.blockedIDs
        for entry in catalogue.entries { names[entry.id] = entry.bot.nickname; if let channel = entry.channel { channelNames[channel.id] = entry.bot.nickname } }
        channels = catalogue.joinedChannels.filter { $0.is_closed != true && !knownClosedChannelIDs.contains($0.id) && ($0.type != "chatbot" || !catalogue.blockedIDs.contains($0.creator_id ?? 0)) }.sorted { title($0).localizedCaseInsensitiveCompare(title($1)) == .orderedAscending }
        if let selected = selection, !channels.contains(where: { $0.id == selected }) {
            leaveSelectedConversation()
        }
    }
    private func reconcileBotSubscriptions(_ catalogue: ChatBotCatalogue) async throws {
        for intent in Array(pendingBotSubscriptions.values) where intent.isConfirmed(in: catalogue) {
            if !intent.blocked, let channel = catalogue.entries.first(where: { $0.id == intent.botID })?.channel {
                try await validateBotMembership(channel, owner: catalogue.ownerID, epoch: catalogue.accountGeneration)
            }
            try botSubscriptionJournal.remove(intent); pendingBotSubscriptions.removeValue(forKey: intent.botID)
        }
    }
    func loadBots() async throws -> ChatBotCatalogue {
        guard !botBrowserBusy else { throw ChatAPIError.connection }
        let epoch = accountGeneration; botBrowserBusy = true
        defer { if epoch == accountGeneration { botBrowserBusy = false } }
        if let account { restoreBotSubscriptions(scope: ChatNotificationAccountScope.make(account: account, userID: currentUserID)) }
        let catalogue = try await botCatalogue()
        if botSubscriptionRecoveryError == nil { try await reconcileBotSubscriptions(catalogue) }
        publishBotCatalogue(catalogue); return catalogue
    }
    private func freshBotEntry(_ original: ChatBotEntry, catalogue: ChatBotCatalogue) async throws -> (ChatBotEntry, ChatBotCatalogue) {
        guard catalogue.accountGeneration == accountGeneration, catalogue.ownerID == currentUserID, botSubscriptionRecoveryError == nil, pendingBotSubscriptions[original.id] == nil else { throw ChatTransferError(interfaceKey: "Check pending bot operations before making another change.") }
        let fresh = try await botCatalogue()
        guard let entry = fresh.entries.first(where: { $0.id == original.id }), entry.bot == original.bot, entry.blocked == original.blocked, entry.channel?.id == original.channel?.id, entry.subscribed == original.subscribed else { throw ChatTransferError(interfaceKey: "The bot or its subscription changed. Refresh the browser before continuing.") }
        return (entry, fresh)
    }
    /// Clears only the saved warning. Nothing is sent.
    func acknowledgeBotSubscription(_ intent: ChatBotSubscriptionIntent) throws {
        guard connected, !botBrowserBusy, botSubscriptionRecoveryError == nil, pendingBotSubscriptions[intent.botID] == intent else { throw ChatAPIError.connection }
        try botSubscriptionJournal.remove(intent); pendingBotSubscriptions.removeValue(forKey: intent.botID)
    }
    @discardableResult func openBot(_ original: ChatBotEntry, catalogue: ChatBotCatalogue) async throws -> Bool {
        guard !isEditingMessage else { throw ChatTransferError(interfaceKey: "Finish editing the current message before opening a conversation.") }
        guard connected, !botBrowserBusy, !sending, !isEditingMessage, !preparingComposerAttachment, attachmentBatch == nil, slashCommandRequest == nil, let api = client else { throw ChatAPIError.connection }
        let epoch = accountGeneration, origin = selection, root = threadRoot?.id; botBrowserBusy = true
        defer { if epoch == accountGeneration { botBrowserBusy = false } }
        let (entry, fresh) = try await freshBotEntry(original, catalogue: catalogue)
        guard origin == selection, root == threadRoot?.id else { throw CancellationError() }
        var result = fresh
        if entry.subscribed, let channel = entry.channel {
            try await validateBotMembership(channel, owner: fresh.ownerID, epoch: epoch)
        } else {
            let intent = ChatBotSubscriptionIntent(botID: entry.id, blocked: false, priorChannelID: entry.channel?.id)
            let receiptScope = botSubscriptionJournal.accountScope
            try botSubscriptionJournal.remember(intent); pendingBotSubscriptions[entry.id] = intent
            var dispatched = false
            do {
                result = try await botCatalogue()
                if !intent.isConfirmed(in: result) {
                    guard let observed = result.entries.first(where: { $0.id == entry.id }), observed.bot == entry.bot, observed.blocked == entry.blocked, observed.channel?.id == entry.channel?.id, observed.subscribed == entry.subscribed else { throw ChatTransferError(interfaceKey: "The bot changed before subscribing. Refresh the browser.") }
                    let channel = try await Self.dispatching(&dispatched) { try await api.initiateChatbot(userID: entry.id) }; try checkConversationSession(epoch)
                    result = try await ChatConfirmation.settled {
                        let result = try await botCatalogue()
                        guard result.entries.first(where: { $0.id == entry.id })?.channel?.id == channel.id, intent.isConfirmed(in: result) else { throw ChatAPIError.invalidResponse }
                        return result
                    }
                }
                guard intent.isConfirmed(in: result), let canonical = result.entries.first(where: { $0.id == entry.id })?.channel else { throw ChatAPIError.invalidResponse }
                try await validateBotMembership(canonical, owner: fresh.ownerID, epoch: epoch)
                try botSubscriptionJournal.remove(intent); pendingBotSubscriptions.removeValue(forKey: entry.id)
            } catch {
                if dispatched { ChatLog.unconfirmed(error) }
                if !dispatched {
                    do { try botSubscriptionJournal.removeUndispatched(intent, originalScope: receiptScope); if epoch == accountGeneration { pendingBotSubscriptions.removeValue(forKey: entry.id) } }
                    catch { guard epoch == accountGeneration else { throw CancellationError() }; throw ChatTransferError(interfaceKey: "No subscription was sent, but its saved receipt could not be cleared. Refresh to check the pending operation.") }
                    guard epoch == accountGeneration else { throw CancellationError() }; throw error
                }
                guard epoch == accountGeneration else { throw CancellationError() }
                throw ChatTransferError(interfaceKey: "The bot subscription could not be confirmed. Its pending operation was saved. Refresh to check the result; it will not be sent again automatically.")
            }
        }
        try checkConversationSession(epoch)
        publishBotCatalogue(result)
        guard origin == selection, root == threadRoot?.id, let channel = result.entries.first(where: { $0.id == entry.id && $0.subscribed })?.channel else { return false }
        closeThread(); if selection == channel.id { loadSelection() } else { selection = channel.id }
        return true
    }
    func unsubscribeBot(_ original: ChatBotEntry, catalogue: ChatBotCatalogue) async throws -> ChatBotCatalogue {
        guard !isEditingMessage else { throw ChatTransferError(interfaceKey: "Finish editing the current message before unsubscribing.") }
        guard connected, !botBrowserBusy, !sending, !isEditingMessage, let api = client else { throw ChatAPIError.connection }
        let epoch = accountGeneration; botBrowserBusy = true
        defer { if epoch == accountGeneration { botBrowserBusy = false } }
        let (entry, fresh) = try await freshBotEntry(original, catalogue: catalogue)
        guard entry.subscribed, let channel = entry.channel else { throw ChatTransferError(interfaceKey: "Only a subscribed bot can be unsubscribed. Refresh the browser.") }
        try await validateBotMembership(channel, owner: fresh.ownerID, epoch: epoch)
        let intent = ChatBotSubscriptionIntent(botID: entry.id, blocked: true, priorChannelID: channel.id)
        let receiptScope = botSubscriptionJournal.accountScope
        try botSubscriptionJournal.remember(intent); pendingBotSubscriptions[entry.id] = intent
        var dispatched = false
        do {
            var result = try await botCatalogue()
            if !intent.isConfirmed(in: result) {
                guard let observed = result.entries.first(where: { $0.id == entry.id }), observed.bot == entry.bot, observed.channel?.id == channel.id, observed.subscribed else { throw ChatTransferError(interfaceKey: "The bot changed before unsubscribing. Refresh the browser.") }
                try await validateBotMembership(channel, owner: fresh.ownerID, epoch: epoch)
                try await Self.dispatching(&dispatched) { try await api.blockChatbot(userID: entry.id) }; try checkConversationSession(epoch)
                result = try await ChatConfirmation.settled {
                    let result = try await botCatalogue()
                    guard intent.isConfirmed(in: result) else { throw ChatAPIError.invalidResponse }
                    return result
                }
            }
            guard intent.isConfirmed(in: result) else { throw ChatAPIError.invalidResponse }
            try botSubscriptionJournal.remove(intent); pendingBotSubscriptions.removeValue(forKey: entry.id)
            publishBotCatalogue(result); return result
        } catch {
            if dispatched { ChatLog.unconfirmed(error) }
            if !dispatched {
                do { try botSubscriptionJournal.removeUndispatched(intent, originalScope: receiptScope); if epoch == accountGeneration { pendingBotSubscriptions.removeValue(forKey: entry.id) } }
                catch { guard epoch == accountGeneration else { throw CancellationError() }; throw ChatTransferError(interfaceKey: "No unsubscribe request was sent, but its saved receipt could not be cleared. Refresh to check the pending operation.") }
                guard epoch == accountGeneration else { throw CancellationError() }; throw error
            }
            guard epoch == accountGeneration else { throw CancellationError() }
            throw ChatTransferError(interfaceKey: "Unsubscribing could not be confirmed. Its pending operation was saved. Refresh to check the result before another change.")
        }
    }
}


extension NativeChatPreviewModel {
    var canPresentQuickSwitcher: Bool {
        connected && !signingOut && !quickSwitcherBusy && !isEditingMessage && !sending && !channelManagementBusy && !botBrowserBusy && !webhookBusy && slashAllowsSubmission("") && slashCommandRequest == nil && !preparingComposerAttachment && attachmentBatch == nil
    }
    private func resetQuickSwitchState() { quickSwitcherBusy = false; pendingConversationStarts = [:]; conversationStartRecoveryError = nil; conversationStartJournal.deactivate() }
    private func restoreConversationStarts(scope: String?) {
        guard let scope else { conversationStartRecoveryError = NativeLocalizedStrings.text("New conversations are disabled because this account could not be identified for recovery."); return }
        do { pendingConversationStarts = Dictionary(uniqueKeysWithValues: try conversationStartJournal.activate(scope: scope).map { ($0.id, $0) }); conversationStartRecoveryError = nil }
        catch { conversationStartRecoveryError = NativeLocalizedStrings.text("Saved conversation operations could not be loaded. Existing conversations can still open; new starts are disabled until storage is repaired.") }
    }
    /// Reads the people, conversations and permissions. Members come from the conversation list or from
    /// what is already known, except those that `check` asks the server for.
    private func quickSwitchSnapshot(checking check: NativeConversationCheck = .init()) async throws -> ChatQuickSwitchSnapshot {
        guard connected, let api = client, let owner = currentUserID else { throw ChatAPIError.connection }
        let epoch = accountGeneration
        let users = try await api.users(); try checkConversationSession(epoch)
        let channels = try await api.channels(); try checkConversationSession(epoch)
        let acl = try await api.channelPermissions(); try checkConversationSession(epoch)
        let blocked: Set<Int64>
        if channels.contains(where: { $0.type == "chatbot" }) { blocked = try await api.blockedChatbotIDs(); try checkConversationSession(epoch) } else { blocked = [] }
        let readable = channels.filter { $0.is_closed != true && !knownClosedChannelIDs.contains($0.id) }
        var members: [Int64: Set<Int64>] = [:]
        var unread: [Int64] = []
        for channel in readable where ["anonymous", "synobot", "chatbot"].contains(channel.type) {
            // My Space and bot conversations belong to this account alone.
            members[channel.id] = channel.type == "anonymous" ? knownMembers(channel, settled: false) : [owner]
            if check.includes(channel, known: channel.type == "anonymous" ? knownMembers(channel, settled: true) : [owner])
                // A list without them would be missing conversations, or offer to start one that exists.
                || check.tolerant && members[channel.id] == nil { unread.append(channel.id); members[channel.id] = nil }
        }
        let fresh = try await NativeMemberReads.all(unread, tolerant: check.tolerant) { try await api.members(channelID: $0) }
        try checkConversationSession(epoch)
        for channel in readable {
            guard let ids = fresh.members[channel.id] else { continue }
            members[channel.id] = Set(ids)
            guard channel.type == "anonymous" else { continue }
            if let known = channelMemberIDs[channel.id] { if Set(known) != Set(ids) { channelMemberIDs[channel.id] = ids.sorted() } }
            else if channelsByID[channel.id] != nil { setMemberIDs(ids.sorted(), channelID: channel.id) }
            compareListedMembers(Set(ids), with: channel)
        }
        var snapshot = try ChatQuickSwitchSnapshot.build(users: users, channels: readable, members: members, ownerID: owner, canStart: acl.allows("channel_anonymous"), blockedBots: blocked, epoch: epoch, nameFormat: nameFormat)
        snapshot.isIncomplete = !fresh.complete
        return snapshot
    }
    private func confirmedConversation(_ intent: ChatConversationStartIntent, in snapshot: ChatQuickSwitchSnapshot) -> ChatQuickSwitchEntry? {
        guard intent.members.contains(snapshot.ownerID) else { return nil }
        return try? existingConversation(members: Set(intent.members), snapshot: snapshot)
    }
    func existingConversation(members: Set<Int64>, snapshot: ChatQuickSwitchSnapshot) throws -> ChatQuickSwitchEntry? {
        let matches = snapshot.entries.filter { $0.channel?.type == "anonymous" && !$0.encrypted && $0.memberIDs == members }
        guard matches.count <= 1 else { throw ChatTransferError(interfaceKey: "More than one conversation matches these people. Open the intended conversation from the sidebar.") }
        return matches.first
    }
    private func validateConversationPeople(_ members: Set<Int64>, reviewed: ChatQuickSwitchSnapshot, fresh: ChatQuickSwitchSnapshot) throws {
        guard reviewed.ownerID == fresh.ownerID, members.contains(fresh.ownerID), members.count >= 2 else { throw ChatAPIError.invalidResponse }
        for id in members where id != fresh.ownerID {
            guard let previous = reviewed.users.first(where: { $0.user_id == id }), let current = fresh.users.first(where: { $0.user_id == id }),
                  previous.canStartConversation, current.canStartConversation, previous.username == current.username, previous.nickname == current.nickname else {
                throw ChatTransferError(interfaceKey: "One of these people changed or is no longer available. Refresh and review the selection again.")
            }
        }
    }
    private func resolveConversationStart(members: Set<Int64>, reviewed: ChatQuickSwitchSnapshot, fresh initial: ChatQuickSwitchSnapshot, expectedExisting: Int64?, epoch: Int, origin: Int64?, root: Int64?) async throws -> (entry: ChatQuickSwitchEntry, snapshot: ChatQuickSwitchSnapshot) {
        try validateConversationPeople(members, reviewed: reviewed, fresh: initial)
        guard origin == selection, root == threadRoot?.id else { throw CancellationError() }
        var fresh = initial
        if let existing = try existingConversation(members: members, snapshot: fresh) {
            guard expectedExisting == nil || existing.channel?.id == expectedExisting else { throw ChatTransferError(interfaceKey: "The reviewed conversation changed. Refresh the selection before opening it.") }
            return (existing, fresh)
        }
        guard expectedExisting == nil else { throw ChatTransferError(interfaceKey: "The reviewed conversation is no longer available. Refresh before starting another.") }
        guard conversationStartRecoveryError == nil, fresh.canStartConversations, liveStatus == .live, let api = client else { throw ChatTransferError(interfaceKey: "New conversations are currently unavailable. Refresh or reconnect.") }
        let intent = ChatConversationStartIntent(members: members)
        guard pendingConversationStarts[intent.id] == nil else { throw ChatTransferError(interfaceKey: "This conversation start is unconfirmed. Refresh checks its result without repeating it.") }
        let scope = conversationStartJournal.accountScope
        runningConversationStart = intent.id
        defer { if runningConversationStart == intent.id { runningConversationStart = nil } }
        try conversationStartJournal.remember(intent); pendingConversationStarts[intent.id] = intent
        var dispatched = false
        do {
            fresh = try await quickSwitchSnapshot(checking: .init(people: [members]))
            try validateConversationPeople(members, reviewed: reviewed, fresh: fresh)
            if try existingConversation(members: members, snapshot: fresh) == nil {
                guard fresh.canStartConversations, origin == selection, root == threadRoot?.id, liveStatus == .live, !isEditingMessage else { throw ChatTransferError(interfaceKey: "The destination or permission changed before starting. Refresh the selection.") }
                let created = try await Self.dispatching(&dispatched) { try await api.initiateConversation(userIDs: intent.members) }; try checkConversationSession(epoch)
                fresh = try await ChatConfirmation.settled {
                    let fresh = try await quickSwitchSnapshot(checking: .init(people: [members]))
                    guard try existingConversation(members: members, snapshot: fresh)?.channel?.id == created.id else { throw ChatAPIError.invalidResponse }
                    return fresh
                }
            }
            guard let confirmed = try existingConversation(members: members, snapshot: fresh) else { throw ChatAPIError.invalidResponse }
            try conversationStartJournal.remove(intent); pendingConversationStarts.removeValue(forKey: intent.id)
            return (confirmed, fresh)
        } catch {
            if dispatched { ChatLog.unconfirmed(error) }
            if !dispatched {
                do { try conversationStartJournal.removeUndispatched(intent, originalScope: scope); if epoch == accountGeneration { pendingConversationStarts.removeValue(forKey: intent.id) } }
                catch { guard epoch == accountGeneration else { throw CancellationError() }; throw ChatTransferError(interfaceKey: "No conversation request was sent, but the saved receipt could not be cleared. Refresh to inspect it.") }
                guard epoch == accountGeneration else { throw CancellationError() }; throw error
            }
            guard epoch == accountGeneration else { throw CancellationError() }
            throw ChatTransferError(interfaceKey: "The conversation start could not be confirmed. Its operation was saved. Refresh to check for the conversation; this request will not be repeated automatically.")
        }
    }
    private func applyConversationRoute(_ routed: ChatQuickSwitchEntry, snapshot: ChatQuickSwitchSnapshot) {
        guard let channel = routed.channel else { return }
        directory = snapshot.users
        channelNames[channel.id] = routed.title
        if !routed.memberIDs.isEmpty { setMemberIDs(routed.memberIDs.sorted(), channelID: channel.id) }
        blockedBotIDs = snapshot.blockedBots
        channels = snapshot.channels.filter { $0.is_closed != true && !knownClosedChannelIDs.contains($0.id) && ($0.type != "chatbot" || !snapshot.blockedBots.contains($0.creator_id ?? 0)) }.sorted { title($0).localizedCaseInsensitiveCompare(title($1)) == .orderedAscending }
        discardPendingNavigation()
        closeThread(); if selection == channel.id { chooseOpenConversation(); loadSelection() } else { selection = channel.id }
    }
    /// What the app already knows, to choose from while the server is asked. Opening checks the choice again.
    func quickSwitchPreview() -> ChatQuickSwitchSnapshot? {
        guard connected, let owner = currentUserID else { return nil }
        let readable = channels.filter { $0.is_closed != true && !knownClosedChannelIDs.contains($0.id) }
        let members = Dictionary(readable.compactMap { channel in
            (["synobot", "chatbot"].contains(channel.type) ? [owner] : knownMembers(channel, settled: false)).map { (channel.id, $0) }
        }, uniquingKeysWith: { first, _ in first })
        return try? .build(users: directory, channels: readable, members: members, ownerID: owner, canStart: channelPermissions?.allows("channel_anonymous") == true, blockedBots: blockedBotIDs, epoch: accountGeneration, nameFormat: nameFormat)
    }
    func loadQuickSwitcher() async throws -> ChatQuickSwitchSnapshot {
        guard connected, !quickSwitcherBusy, !channelManagementBusy else { throw ChatAPIError.connection }
        let epoch = accountGeneration; quickSwitcherBusy = true
        defer { if epoch == accountGeneration { quickSwitcherBusy = false } }
        if let account { restoreConversationStarts(scope: ChatNotificationAccountScope.make(account: account, userID: currentUserID)) }
        // A saved start is only settled by the server's own member list.
        let pending = conversationStartRecoveryError == nil ? Set(pendingConversationStarts.values.map { Set($0.members) }) : []
        let snapshot = try await quickSwitchSnapshot(checking: .init(people: pending, tolerant: true))
        if conversationStartRecoveryError == nil {
            for intent in Array(pendingConversationStarts.values) where confirmedConversation(intent, in: snapshot) != nil { try conversationStartJournal.remove(intent); pendingConversationStarts.removeValue(forKey: intent.id) }
        }
        return snapshot
    }
    /// Clears only the saved warning. Nothing is sent.
    func acknowledgeConversationStart(_ intent: ChatConversationStartIntent) throws {
        guard connected, !quickSwitcherBusy, !channelManagementBusy, pendingConversationStarts[intent.id] == intent else { throw ChatAPIError.connection }
        try conversationStartJournal.remove(intent); pendingConversationStarts.removeValue(forKey: intent.id)
    }
    func peerNames(_ intent: ChatConversationStartIntent) -> String { invitedNames(intent.members.filter { $0 != currentUserID }) }
    func quickSwitchStartPending(_ entry: ChatQuickSwitchEntry, snapshot: ChatQuickSwitchSnapshot) -> Bool {
        pendingConversationStarts[ChatConversationStartIntent(members: entry.memberIDs.union([snapshot.ownerID])).id] != nil
    }
    @discardableResult func openQuickSwitch(_ original: ChatQuickSwitchEntry, snapshot: ChatQuickSwitchSnapshot) async throws -> Bool {
        guard canPresentQuickSwitcher, snapshot.accountGeneration == accountGeneration, snapshot.ownerID == currentUserID, snapshot.entries.contains(where: { $0.id == original.id }), let api = client else { throw ChatAPIError.connection }
        let epoch = accountGeneration, origin = selection, root = threadRoot?.id
        quickSwitcherBusy = true; defer { if epoch == accountGeneration { quickSwitcherBusy = false } }
        // Only the chosen conversation is checked again; the others are not needed to open it.
        var fresh = try await quickSwitchSnapshot(checking: original.channel.map { .init(channelIDs: [$0.id]) }
            ?? .init(people: original.person.map { [[snapshot.ownerID, $0.user_id]] } ?? []))
        guard origin == selection, root == threadRoot?.id else { throw CancellationError() }
        var entry: ChatQuickSwitchEntry?
        if let channel = original.channel {
            entry = fresh.entries.first { $0.channel?.id == channel.id }
            guard let current = entry, let canonical = current.channel, canonical.type == channel.type, canonical.encrypted == channel.encrypted, canonical.channel_key_enc == channel.channel_key_enc, canonical.name == channel.name, current.memberIDs == original.memberIDs else { throw ChatTransferError(interfaceKey: "This conversation changed. Refresh the switcher before opening it.") }
        } else if let peer = original.person {
            entry = fresh.entries.first { $0.kind == .person && $0.person?.user_id == peer.user_id }
            guard let current = entry, current.person?.username == peer.username, current.person?.nickname == peer.nickname else { throw ChatTransferError(interfaceKey: "This person changed or is no longer available. Refresh the switcher.") }
        }
        guard let chosen = entry else { throw ChatAPIError.invalidResponse }
        if chosen.channel == nil {
            guard let peer = chosen.person else { throw ChatAPIError.invalidResponse }
            let result = try await resolveConversationStart(members: [snapshot.ownerID, peer.user_id], reviewed: snapshot, fresh: fresh, expectedExisting: nil, epoch: epoch, origin: origin, root: root)
            entry = result.entry; fresh = result.snapshot
        }
        try checkConversationSession(epoch)
        guard origin == selection, root == threadRoot?.id, !isEditingMessage, let routed = entry, let channel = routed.channel else { return false }
        if channel.type == "chatbot", pendingBotSubscriptions[channel.creator_id ?? 0] != nil || botSubscriptionRecoveryError != nil { throw ChatTransferError(interfaceKey: "Check this bot’s pending operation in Browse bots first.") }
        applyConversationRoute(routed, snapshot: fresh)
        return true
    }
}

extension NativeChatPreviewModel {
    var canEditChannelAlerts: Bool { connected && selectedChannel.map { $0.is_closed != true && $0.is_joined != false && ["public","private","anonymous","synobot","chatbot"].contains($0.type) } == true }
    private func channelAlertsSource(_ id: Int64, expected: Int) async throws -> (ChatChannel, Set<Int64>?) {
        guard connected, let api = client else { throw ChatAPIError.connection }
        let values = try await api.channels(); try checkChannelAlertsSession(expected)
        guard Set(values.map(\.id)).count == values.count, let channel = values.first(where: { $0.id == id }), channel.is_closed != true, channel.is_joined != false, !knownClosedChannelIDs.contains(channel.id),
              ["public","private","anonymous","synobot","chatbot"].contains(channel.type) else { throw ChatTransferError(interfaceKey: "This conversation is no longer available. Close these settings and refresh.") }
        if ["anonymous","synobot","chatbot"].contains(channel.type) {
            let ids = try await api.members(channelID: id); try checkChannelAlertsSession(expected)
            guard let me = currentUserID, ids.contains(me), ids.allSatisfy({ $0 > 0 }), Set(ids).count == ids.count else { throw ChatAPIError.invalidResponse }
            return (channel, Set(ids))
        }
        return (channel, nil)
    }
    private func checkChannelAlertsSession(_ epoch: Int) throws {
        try Task.checkCancellation(); guard connected, epoch == accountGeneration else { throw CancellationError() }
    }
    private func matchingAlertSource(_ source: ChatChannelAlertsSnapshot, channel: ChatChannel, members: Set<Int64>?) -> Bool {
        source.channel.id == channel.id && source.channel.type == channel.type && source.channel.name == channel.name && source.channel.encrypted == channel.encrypted && source.channel.channel_key_enc == channel.channel_key_enc && source.memberIDs == members
    }
    func loadChannelAlerts(channelID: Int64) async throws -> ChatChannelAlertsSnapshot {
        guard connected, !channelAlertsBusy, let api = client else { throw ChatAPIError.connection }
        let epoch = accountGeneration; channelAlertsBusy = true
        defer { if epoch == accountGeneration { channelAlertsBusy = false } }
        let (channel, members) = try await channelAlertsSource(channelID, expected: epoch)
        let settings = try await api.channelAlerts(channelID: channelID); try checkChannelAlertsSession(epoch)
        channelAlertsNeedRefresh.remove(channelID)
        return .init(channel: channel, memberIDs: members, settings: settings, accountGeneration: epoch)
    }
    func saveChannelAlerts(original: ChatChannelAlertsSnapshot, draft: ChatChannelAlertsDraft) async throws -> ChatChannelAlertsSnapshot {
        guard connected, !channelAlertsBusy, !channelAlertsNeedRefresh.contains(original.channel.id), original.accountGeneration == accountGeneration, let api = client else { throw ChatAPIError.connection }
        let patch = try draft.patch(from: original.settings, channel: original.channel)
        guard !patch.isEmpty else { throw ChatAPIError.invalidResponse }
        let epoch = accountGeneration; channelAlertsBusy = true; var dispatched = false
        defer { if epoch == accountGeneration { channelAlertsBusy = false } }
        do {
            let (current, members) = try await channelAlertsSource(original.channel.id, expected: epoch)
            guard matchingAlertSource(original, channel: current, members: members) else { throw ChatPreferenceUpdateFailure(uncertain: false, message: NativeLocalizedStrings.text("This conversation changed. Refresh before saving its notification settings.")) }
            let before = try await api.channelAlerts(channelID: current.id); try checkChannelAlertsSession(epoch)
            guard patch.keys.allSatisfy({ before.fields[$0] == original.settings.fields[$0] }) else { throw ChatPreferenceUpdateFailure(uncertain: false, message: NativeLocalizedStrings.text("These notification modes changed in another client. Refresh before saving.")) }
            try await Self.dispatching(&dispatched) { try await api.setChannelAlerts(channel: current, patch: patch) }; try checkChannelAlertsSession(epoch)
            let (after, confirmed, confirmedMembers) = try await ChatConfirmation.settled(after:dispatched) {
                let after = try await api.channelAlerts(channelID: current.id); try checkChannelAlertsSession(epoch)
                let (confirmed, confirmedMembers) = try await channelAlertsSource(current.id, expected: epoch)
                guard matchingAlertSource(original, channel: confirmed, members: confirmedMembers), patch.allSatisfy({ after.fields[$0.key] == $0.value }) else { throw ChatAPIError.invalidResponse }
                return (after, confirmed, confirmedMembers)
            }
            // Reload the sidebar's personal preference projection; alert delivery
            // continues to consume the server's notification events.
            channels = (channels.filter { $0.id != confirmed.id } + [confirmed]).sorted { title($0).localizedCaseInsensitiveCompare(title($1)) == .orderedAscending }
            return .init(channel: confirmed, memberIDs: confirmedMembers, settings: after, accountGeneration: epoch)
        } catch {
            guard epoch == accountGeneration else { throw CancellationError() }
            if dispatched { ChatLog.unconfirmed(error) }
            if dispatched { channelAlertsNeedRefresh.insert(original.channel.id); throw ChatPreferenceUpdateFailure(uncertain: true, message: NativeLocalizedStrings.text("The notification change could not be confirmed. Refresh to check the server before saving again.")) }
            throw error
        }
    }
}

extension NativeChatPreviewModel {
    private func refreshSidebarAnchor() {
        sidebarAnchor = selection.flatMap { id in channels.first(where: { $0.id == id }).map { ChatSidebarProjection.anchor($0, pinUnread: sidebarSettings?.sidebar_pinning_unread == true) } }
    }
    func sidebarSections(query: String) -> [ChatSidebarSection] {
        let inputs = NativeSidebarInputs(query: query, pinUnread: sidebarSettings?.sidebar_pinning_unread == true, selectedID: selection, anchor: sidebarAnchor,
                                         closed: knownClosedChannelIDs, blockedBots: blockedBotIDs, notifyType: serverPolicy.notifyType)
        if let sidebarCache, sidebarCache.inputs == inputs { return sidebarCache.sections }
        let sections = ChatSidebarProjection.sections(channels: channels, pinUnread: inputs.pinUnread, selectedID: selection, anchor: sidebarAnchor, closed: knownClosedChannelIDs, blockedBots: blockedBotIDs, query: query, notifyType: inputs.notifyType, title: title, searchNames: { channel in
            let ids: Set<Int64>
            if channel.type == "anonymous" { ids = Set((self.channelMemberIDs[channel.id] ?? []).filter { $0 != self.currentUserID }) }
            else if channel.type == "chatbot", let creator = channel.creator_id { ids = [creator] }
            else { return [] }
            return ids.compactMap { self.usersByID[$0] }.flatMap { [$0.nickname, $0.username ?? ""] }
        })
        sidebarCache = (inputs, sections)
        return sections
    }
    private func refreshSidebarSettingsInBackground() {
        guard connected, !sidebarSettingsBusy, let api = client else { return }
        let epoch = accountGeneration, revision = UUID(); sidebarReadRevision = revision
        eventTasks[revision] = Task { [weak self] in
            defer { self?.eventTasks[revision] = nil }
            let settings = try? await api.sidebarSettings()
            guard let self, !Task.isCancelled, self.accountGeneration == epoch, self.sidebarReadRevision == revision, !self.sidebarSettingsBusy, let settings else { return }
            self.sidebarSettings = settings
        }
    }
    func loadSidebarSettings() async throws -> ChatSidebarSettingsSnapshot {
        try await waitWhile(sidebarSettingsBusy)
        guard connected, !sidebarSettingsBusy, let api = client else { throw ChatAPIError.connection }
        let epoch = accountGeneration; sidebarSettingsBusy = true; sidebarReadRevision = UUID()
        defer { if epoch == accountGeneration { sidebarSettingsBusy = false } }
        let settings = try await api.sidebarSettings(); try checkConversationSession(epoch)
        sidebarSettings = settings; sidebarSettingsNeedRefresh = false
        return .init(settings: settings, accountGeneration: epoch)
    }
    func saveSidebarSettings(original: ChatSidebarSettingsSnapshot, pinUnread: Bool) async throws -> ChatSidebarSettingsSnapshot {
        guard connected, !sidebarSettingsBusy, !sidebarSettingsNeedRefresh, original.accountGeneration == accountGeneration, original.settings.sidebar_pinning_unread != pinUnread, let api = client else { throw ChatAPIError.connection }
        let epoch = accountGeneration; sidebarSettingsBusy = true; sidebarReadRevision = UUID(); var dispatched = false
        defer { if epoch == accountGeneration { sidebarSettingsBusy = false } }
        do {
            let before = try await api.sidebarSettings(); try checkConversationSession(epoch)
            guard before == original.settings else { throw ChatPreferenceUpdateFailure(uncertain:false,message:NativeLocalizedStrings.text("The sidebar preference changed in another client. Refresh before saving.")) }
            let requested = ChatSidebarSettings(sidebar_pinning_unread:pinUnread)
            try await Self.dispatching(&dispatched) { try await api.setSidebarSettings(requested) }; try checkConversationSession(epoch)
            let after = try await ChatConfirmation.settled(after:dispatched) {
                let after = try await api.sidebarSettings(); try checkConversationSession(epoch)
                guard after == requested else { throw ChatAPIError.invalidResponse }
                return after
            }
            sidebarSettings = after
            return .init(settings:after,accountGeneration:epoch)
        } catch {
            guard epoch == accountGeneration else { throw CancellationError() }
            if dispatched { ChatLog.unconfirmed(error) }
            if dispatched { sidebarSettingsNeedRefresh = true; throw ChatPreferenceUpdateFailure(uncertain:true,message:NativeLocalizedStrings.text("The sidebar change could not be confirmed. Refresh to check the server before saving again.")) }
            throw error
        }
    }
}

extension NativeChatPreviewModel {
    var nameFormat: ChatNameFormat { nameSettings?.prefer_user_name_format ?? .nickname }
    func displayName(_ user: ChatUser) -> String { nameFormat.display(user) }
    func additionalName(_ user: ChatUser) -> String? { nameFormat.additional(user) }
    private func rebuildDisplayNames() {
        names = Dictionary(directory.map { ($0.user_id, displayName($0)) }, uniquingKeysWith: { first,_ in first })
    }
    /// The name format can be changed on another device. Presence and photo updates arrive as the same
    /// event, so the server is asked once for a burst, and not at all when the event shows no change.
    private func refreshNameFormat(after payload: ChatJSON) {
        if let format = payload["user_props"]?["preference"]?["prefer_user_name_format"]?.string.flatMap(ChatNameFormat.init(rawValue:)), format == nameSettings?.prefer_user_name_format { return }
        refreshNameSettingsInBackground(after: 1)
    }
    private func refreshNameSettingsInBackground(after delay: TimeInterval = 0) {
        guard connected, !nameSettingsBusy, let api = client else { return }
        let epoch = accountGeneration, revision = UUID()
        eventTasks[nameReadRevision]?.cancel(); nameReadRevision = revision
        eventTasks[revision] = Task { [weak self] in
            defer { self?.eventTasks[revision] = nil }
            if delay > 0 { do { try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) } catch { return } }
            let settings = try? await api.nameSettings()
            guard let self, !Task.isCancelled, self.accountGeneration == epoch, self.nameReadRevision == revision, !self.nameSettingsBusy, let settings,
                  // Assigning it rebuilds every name.
                  self.nameSettings != settings else { return }
            self.nameSettings = settings
        }
    }
    func loadNameSettings() async throws -> ChatNameSettingsSnapshot {
        try await waitWhile(nameSettingsBusy)
        guard connected, !nameSettingsBusy, let api = client else { throw ChatAPIError.connection }
        let epoch = accountGeneration; nameSettingsBusy = true; nameReadRevision = UUID()
        defer { if epoch == accountGeneration { nameSettingsBusy = false } }
        let settings = try await api.nameSettings(); try checkConversationSession(epoch)
        nameSettings = settings; nameSettingsNeedRefresh = false
        return .init(settings:settings,accountGeneration:epoch)
    }
    func saveNameSettings(original: ChatNameSettingsSnapshot, format: ChatNameFormat) async throws -> ChatNameSettingsSnapshot {
        guard connected, !nameSettingsBusy, !nameSettingsNeedRefresh, original.accountGeneration == accountGeneration, original.settings.prefer_user_name_format != format, let api = client else { throw ChatAPIError.connection }
        let epoch = accountGeneration; nameSettingsBusy = true; nameReadRevision = UUID(); var dispatched = false
        defer { if epoch == accountGeneration { nameSettingsBusy = false } }
        do {
            let before = try await api.nameSettings(); try checkConversationSession(epoch)
            guard before == original.settings else {
                nameSettingsNeedRefresh = true
                throw ChatPreferenceUpdateFailure(uncertain: false, message: NativeLocalizedStrings.text("The name preference changed in another client. Refresh before saving."))
            }
            let requested = ChatNameSettings(prefer_user_name_format:format)
            try await Self.dispatching(&dispatched) { try await api.setNameSettings(requested) }; try checkConversationSession(epoch)
            let after = try await ChatConfirmation.settled(after:dispatched) {
                let after = try await api.nameSettings(); try checkConversationSession(epoch)
                guard after == requested else { throw ChatAPIError.invalidResponse }
                return after
            }
            nameSettings = after
            return .init(settings:after,accountGeneration:epoch)
        } catch {
            guard epoch == accountGeneration else { throw CancellationError() }
            if dispatched { ChatLog.unconfirmed(error) }
            if dispatched { nameSettingsNeedRefresh = true; throw ChatPreferenceUpdateFailure(uncertain:true,message:NativeLocalizedStrings.text("The name preference change could not be confirmed. Refresh to check the server before saving again.")) }
            throw error
        }
    }
}


extension NativeChatPreviewModel {
    private func refreshAppearanceSettingsInBackground() {
        guard connected, !appearanceSettingsBusy, let api = client else { return }
        let epoch = accountGeneration, revision = UUID(); appearanceReadRevision = revision
        eventTasks[revision] = Task { [weak self] in
            defer { self?.eventTasks[revision] = nil }
            let settings = try? await api.appearanceSettings()
            guard let self, !Task.isCancelled, self.accountGeneration == epoch,
                  self.appearanceReadRevision == revision, !self.appearanceSettingsBusy, let settings else { return }
            self.appearanceSettings = settings
        }
    }
    func loadAppearanceSettings() async throws -> ChatAppearanceSettingsSnapshot {
        try await waitWhile(appearanceSettingsBusy)
        guard connected, !appearanceSettingsBusy, let api = client else { throw ChatAPIError.connection }
        let epoch = accountGeneration; appearanceSettingsBusy = true; appearanceReadRevision = UUID()
        defer { if epoch == accountGeneration { appearanceSettingsBusy = false } }
        let settings = try await api.appearanceSettings(); try checkConversationSession(epoch)
        try Task.checkCancellation()
        appearanceSettings = settings; appearanceSettingsNeedRefresh = false
        return .init(settings: settings, accountGeneration: epoch)
    }
    func saveAppearanceSettings(original: ChatAppearanceSettingsSnapshot, desired: ChatAppearanceSettings) async throws -> ChatAppearanceSettingsSnapshot {
        guard connected, !appearanceSettingsBusy, !appearanceSettingsNeedRefresh,
              original.accountGeneration == accountGeneration, let api = client else { throw ChatAPIError.connection }
        let patch = try ChatAppearanceSettingsPatch(original: original.settings, desired: desired)
        let epoch = accountGeneration; appearanceSettingsBusy = true; appearanceReadRevision = UUID()
        var dispatched = false
        defer { if epoch == accountGeneration { appearanceSettingsBusy = false } }
        do {
            let before = try await api.appearanceSettings(); try checkConversationSession(epoch)
            try Task.checkCancellation()
            guard patch.matches(current: before, original: original.settings) else {
                throw ChatPreferenceUpdateFailure(uncertain: false, message: NativeLocalizedStrings.text("Appearance changed in another client. Refresh before saving."))
            }
            _ = try api.requestForCall(api: "SYNO.Chat.User.Preference", method: "set", version: 4, parameters: patch.parameters)
            try await Self.dispatching(&dispatched) { try await api.setAppearanceSettings(patch) }; try checkConversationSession(epoch)
            let after = try await ChatConfirmation.settled(after:dispatched) {
                let after = try await api.appearanceSettings(); try checkConversationSession(epoch)
                try Task.checkCancellation()
                guard patch.matches(current: after, original: desired) else { throw ChatAPIError.invalidResponse }
                return after
            }
            appearanceSettings = after
            return .init(settings: after, accountGeneration: epoch)
        } catch {
            guard epoch == accountGeneration else { throw CancellationError() }
            if dispatched { ChatLog.unconfirmed(error) }
            if dispatched {
                appearanceSettingsNeedRefresh = true
                throw ChatPreferenceUpdateFailure(uncertain: true, message: NativeLocalizedStrings.text("The appearance change could not be confirmed. Refresh to check the account before saving again."))
            }
            throw error
        }
    }
    func loadAppearanceWallpaper(_ settings: ChatAppearanceSettings) async throws -> Data? {
        guard connected, let api = client else { throw ChatAPIError.connection }
        let epoch = accountGeneration
        let data = try await api.appearanceWallpaper(settings)
        try checkConversationSession(epoch); try Task.checkCancellation()
        return data
    }
}

extension NativeChatPreviewModel {
    private func restoreEncryptedConversationRecovery(scope:String?) {
        encryptedConversationRecoveryScope = scope;pendingEncryptedConversationStarts = [:]
        guard let scope else { encryptedConversationRecoveryError = NativeLocalizedStrings.text("This account could not be identified for encrypted conversation recovery.");return }
        do { pendingEncryptedConversationStarts = Dictionary(uniqueKeysWithValues:try encryptedConversationJournal.activate(scope:scope).map { ($0.id,$0) });encryptedConversationRecoveryError = nil }
        catch { encryptedConversationRecoveryError = NativeLocalizedStrings.text("Saved encrypted conversation state could not be loaded. Repair storage and refresh before starting another encrypted conversation.") }
    }
    private func finalEncryptedConversationPreflight(api:ChatAPIClient,epoch:Int,keyEpoch:Int,owner:ChatEncryptionKeyPair,plan:ChatEncryptedConversationStart) async throws -> [ChatUser] {
        let permissions = try await api.channelPermissions();try checkConversationSession(epoch)
        guard permissions.allows("channel_anonymous") else { throw ChatTransferError(interfaceKey:"Your account cannot start conversations.") }
        let fresh = try await api.encryptionConversationDirectory(ownerID:plan.ownerID);try checkConversationSession(epoch);try checkCanInteract()
        guard !sending,!isEditingMessage,encryptionUnlocked,keyEpoch == encryptionGeneration,
              currentUserID == plan.ownerID,let cached = encryptionKeyPair,
              fresh.owner == ChatEncryptionOwnerState(userID:plan.ownerID,pair:owner),
              fresh.owner == ChatEncryptionOwnerState(userID:plan.ownerID,pair:cached) else { throw CancellationError() }
        let selected = fresh.users.filter { plan.userIDs.contains($0.user_id) }
        try plan.validate(owner:owner,users:selected,encryption:encryption)
        return selected
    }
    func refreshEncryptedConversationRecovery(expectedGeneration:Int) throws {
        try checkConversationSession(expectedGeneration)
        guard !channelManagementBusy else { throw ChatAPIError.connection }
        restoreEncryptedConversationRecovery(scope:encryptedConversationRecoveryScope)
        if let error = encryptedConversationRecoveryError { throw ChatTransferError(message:error) }
    }
    func acknowledgeEncryptedConversationStart(_ intent:ChatEncryptedConversationIntent,expectedGeneration:Int) throws {
        try refreshEncryptedConversationRecovery(expectedGeneration:expectedGeneration)
        guard pendingEncryptedConversationStarts[intent.id] == intent,intent.ownerID == currentUserID else { throw ChatAPIError.connection }
        do { try encryptedConversationJournal.remove(intent);pendingEncryptedConversationStarts.removeValue(forKey:intent.id) }
        catch { encryptedConversationRecoveryError = NativeLocalizedStrings.text("The saved encrypted conversation warning could not be cleared.");throw error }
    }
    private func encryptedCheck(_ intent:ChatEncryptedConversationIntent) -> NativeConversationCheck {
        .init(channelIDs:Set([intent.candidateChannelID].compactMap { $0 }),people:[Set(intent.memberIDs)])
    }
    private func matchingEncryptedConversation(_ members:Set<Int64>,snapshot:ChatQuickSwitchSnapshot) throws -> ChatQuickSwitchEntry? {
        let matches = snapshot.entries.filter { $0.channel?.type == "anonymous" && $0.encrypted && $0.channel?.is_joined == true && $0.memberIDs == members }
        guard matches.count <= 1 else { throw ChatTransferError(interfaceKey:"More than one encrypted conversation matches these people. Open the intended conversation from the sidebar.") }
        return matches.first
    }
    func existingEncryptedConversation(members:Set<Int64>,snapshot:ChatQuickSwitchSnapshot) throws -> ChatQuickSwitchEntry? { try matchingEncryptedConversation(members,snapshot:snapshot) }
    func prepareEncryptedConversationOpen(_ intent:ChatEncryptedConversationIntent,expectedGeneration:Int) async throws -> ChatEncryptedConversationOpenReview {
        let keyEpoch = encryptionGeneration
        let status = try await checkEncryptedConversationStart(intent,expectedGeneration:expectedGeneration)
        guard [.verified,.existingNeedsReview].contains(status.status),encryptionUnlocked,keyEpoch == encryptionGeneration,
              pendingEncryptedConversationStarts[intent.id] == intent,let owner = encryptionKeyPair else { throw ChatTransferError(interfaceKey:"Unlock encryption and verify this conversation before opening it.") }
        let snapshot = try await quickSwitchSnapshot(checking:encryptedCheck(intent));try checkConversationSession(expectedGeneration)
        let current = encryptedConversationRecoveryResult(intent,snapshot:snapshot,owner:owner)
        guard current == status,keyEpoch == encryptionGeneration,pendingEncryptedConversationStarts[intent.id] == intent,let id = current.candidateChannelID,
              let channel = snapshot.channels.first(where:{ $0.id == id }) else { throw ChatAPIError.invalidResponse }
        return .init(intent:intent,channel:channel,accountGeneration:expectedGeneration,keyGeneration:keyEpoch,requiresExistingReview:status.status == .existingNeedsReview,participants:snapshot.users.filter { intent.memberIDs.contains($0.user_id) })
    }
    func openRecoveredEncryptedConversation(_ review:ChatEncryptedConversationOpenReview) async throws {
        let epoch = review.accountGeneration,keyEpoch = review.keyGeneration,intent = review.intent
        let origin = selection,originThread = threadRoot?.id
        try checkConversationSession(epoch)
        guard !channelManagementBusy,encryptionUnlocked,keyEpoch == encryptionGeneration,pendingEncryptedConversationStarts[intent.id] == intent,
              let owner = encryptionKeyPair,let api = client else { throw ChatAPIError.connection }
        channelManagementBusy = true;defer { if epoch == accountGeneration { channelManagementBusy = false } }
        let first = try await quickSwitchSnapshot(checking:encryptedCheck(intent));try checkConversationSession(epoch)
        let snapshot = try await quickSwitchSnapshot(checking:encryptedCheck(intent));try checkConversationSession(epoch)
        let fresh = try await api.encryptionConversationDirectory(ownerID:intent.ownerID);try checkConversationSession(epoch)
        guard keyEpoch == encryptionGeneration,encryptionUnlocked,pendingEncryptedConversationStarts[intent.id] == intent,
              currentUserID == intent.ownerID,fresh.owner == ChatEncryptionOwnerState(userID:intent.ownerID,pair:owner),intent.matchesReviewedKeys(fresh.users),
              review.participants.allSatisfy({ person in fresh.users.contains { $0.user_id == person.user_id && $0.username == person.username && $0.nickname == person.nickname } }) else { throw CancellationError() }
        let status = encryptedConversationRecoveryResult(intent,snapshot:snapshot,owner:fresh.owner.pair)
        let expected:ChatEncryptedConversationRecovery.Status = review.requiresExistingReview ? .existingNeedsReview : .verified
        guard origin == selection,originThread == threadRoot?.id,!isEditingMessage,
              status == encryptedConversationRecoveryResult(intent,snapshot:first,owner:fresh.owner.pair),status.status == expected,status.candidateChannelID == review.channel.id,
              let route = try matchingEncryptedConversation(Set(intent.memberIDs),snapshot:snapshot),let channel = route.channel,
              channel.id == review.channel.id,let old = review.channel.channel_key_enc,let current = channel.channel_key_enc,
              try ChatContentCrypto.decodeBase64(old) == ChatContentCrypto.decodeBase64(current) else { throw ChatTransferError(interfaceKey:"The conversation changed after review. Check its status again before opening it.") }
        do { try encryptedConversationJournal.remove(intent);pendingEncryptedConversationStarts.removeValue(forKey:intent.id) }
        catch { encryptedConversationRecoveryError = NativeLocalizedStrings.text("The conversation is verified, but its saved warning could not be cleared.") }
        applyConversationRoute(route,snapshot:snapshot)
    }
    private func encryptedConversationRecoveryResult(_ intent:ChatEncryptedConversationIntent,snapshot:ChatQuickSwitchSnapshot,owner:ChatEncryptionKeyPair) -> ChatEncryptedConversationRecovery.Result {
        let observations = snapshot.channels.map { channel in
            ChatEncryptedConversationRecovery.Snapshot(channel:channel,memberIDs:snapshot.entries.first(where:{ $0.channel?.id == channel.id }).map { Array($0.memberIDs) })
        }
        return ChatEncryptedConversationRecovery.evaluate(intent,owner:owner,users:snapshot.users,snapshots:observations,encryption:encryption)
    }
    /// Read-only: does not clear a receipt, switch conversations or repeat a request.
    func checkEncryptedConversationStart(_ intent:ChatEncryptedConversationIntent,expectedGeneration:Int) async throws -> ChatEncryptedConversationRecovery.Result {
        try refreshEncryptedConversationRecovery(expectedGeneration:expectedGeneration)
        guard pendingEncryptedConversationStarts[intent.id] == intent,intent.ownerID == currentUserID,let api = client else { throw ChatAPIError.connection }
        let keyEpoch = encryptionGeneration
        channelManagementBusy = true;defer { if expectedGeneration == accountGeneration { channelManagementBusy = false } }
        let owner = try await api.encryptionOwnerState(userID:intent.ownerID);try checkConversationSession(expectedGeneration)
        var snapshot = try await quickSwitchSnapshot(checking:encryptedCheck(intent));try checkConversationSession(expectedGeneration)
        let first = encryptedConversationRecoveryResult(intent,snapshot:snapshot,owner:owner.pair)
        snapshot = try await quickSwitchSnapshot(checking:encryptedCheck(intent));try checkConversationSession(expectedGeneration)
        let freshOwner = try await api.encryptionOwnerState(userID:intent.ownerID);try checkConversationSession(expectedGeneration)
        guard freshOwner == owner,keyEpoch == encryptionGeneration,pendingEncryptedConversationStarts[intent.id] == intent else { throw CancellationError() }
        let result = encryptedConversationRecoveryResult(intent,snapshot:snapshot,owner:freshOwner.pair)
        guard result == first else { throw ChatTransferError(interfaceKey:"The encrypted conversation changed while checking. Refresh its status again.") }
        return result
    }
    /// One reviewed account transaction. The ordinary start path is independent.
    func startEncryptedConversation(with peers:Set<Int64>,reviewed:ChatQuickSwitchSnapshot) async throws {
        try ChatConversationLimit.validate(peers:peers.count)
        let epoch = accountGeneration,keyEpoch = encryptionGeneration,origin = selection,root = threadRoot?.id
        try checkNoOpenEdit()
        guard !sending else { throw ChatTransferError(interfaceKey:"Another message is still being sent. Try again in a moment.") }
        try refreshEncryptedConversationRecovery(expectedGeneration:epoch)
        guard canInteract,!channelManagementBusy,encryptionUnlocked,liveStatus == .live,
              let api = client,let ownerID = currentUserID,let owner = encryptionKeyPair,
              reviewed.accountGeneration == epoch,reviewed.ownerID == ownerID,!peers.isEmpty,!peers.contains(ownerID),peers.allSatisfy({ $0 > 0 }),
              pendingEncryptedConversationStarts.isEmpty else { throw ChatAPIError.connection }
        let members = peers.union([ownerID]),users = reviewed.users.filter { members.contains($0.user_id) }
        let plan = try ChatEncryptedConversationStart(ownerID:ownerID,owner:owner,users:users,encryption:encryption)
        guard Set(plan.userIDs) == members else { throw ChatAPIError.invalidResponse }
        let reviewedExisting = try matchingEncryptedConversation(members,snapshot:reviewed)?.channel?.id
        channelManagementBusy = true;defer { if epoch == accountGeneration { channelManagementBusy = false } }
        try await checkEncryptedCreationContext(api:api,expected:epoch,keyEpoch:keyEpoch,ownerID:ownerID,owner:owner,permission:"channel_anonymous")
        var snapshot = try await quickSwitchSnapshot(checking:.init(people:[members]));try checkConversationSession(epoch)
        try validateConversationPeople(members,reviewed:reviewed,fresh:snapshot)
        try plan.validate(owner:owner,users:snapshot.users.filter { members.contains($0.user_id) },encryption:encryption)
        guard origin == selection,root == threadRoot?.id,keyEpoch == encryptionGeneration else { throw CancellationError() }
        if let existing = try matchingEncryptedConversation(members,snapshot:snapshot) {
            guard reviewedExisting == nil || existing.channel?.id == reviewedExisting,let channel = existing.channel else { throw ChatAPIError.invalidResponse }
            // A key made for another key pair is explained in the conversation itself.
            if !hasUnusableKey(channel) { _ = try encryption.key(for:channel) }
            let confirmed = try await quickSwitchSnapshot(checking:.init(people:[members]));try checkConversationSession(epoch)
            try plan.validate(owner:owner,users:confirmed.users.filter { members.contains($0.user_id) },encryption:encryption)
            guard let route = try matchingEncryptedConversation(members,snapshot:confirmed),route.channel?.id == channel.id,route.channel?.channel_key_enc == channel.channel_key_enc else { throw ChatAPIError.invalidResponse }
            _ = try await finalEncryptedConversationPreflight(api:api,epoch:epoch,keyEpoch:keyEpoch,owner:owner,plan:plan)
            guard origin == selection,root == threadRoot?.id,!isEditingMessage else { throw CancellationError() }
            applyConversationRoute(route,snapshot:confirmed);return
        }
        guard reviewedExisting == nil else { throw ChatTransferError(interfaceKey:"The reviewed encrypted conversation is no longer available. Refresh before starting another.") }
        guard !serverPolicy.encryptionDisabled else { throw ChatTransferError(interfaceKey:"Your administrator has turned off encryption for new conversations.") }
        var intent = try ChatEncryptedConversationIntent(plan:plan,owner:owner)
        let scope = encryptedConversationJournal.accountScope
        do { try encryptedConversationJournal.rememberAsOnlyPending(intent) }
        catch { encryptedConversationRecoveryError = NativeLocalizedStrings.text("The encrypted conversation receipt could not be saved. Refresh recovery before trying again.");throw error }
        pendingEncryptedConversationStarts[intent.id] = intent
        var dispatched = false
        do {
            snapshot = try await quickSwitchSnapshot(checking:.init(people:[members]));try checkConversationSession(epoch)
            try validateConversationPeople(members,reviewed:reviewed,fresh:snapshot)
            try plan.validate(owner:owner,users:snapshot.users.filter { members.contains($0.user_id) },encryption:encryption)
            guard try matchingEncryptedConversation(members,snapshot:snapshot) == nil else { throw ChatTransferError(interfaceKey:"An encrypted conversation appeared before creation. Refresh and review it instead.") }
            let dispatchUsers = try await finalEncryptedConversationPreflight(api:api,epoch:epoch,keyEpoch:keyEpoch,owner:owner,plan:plan)
            try checkCanInteract()
            guard origin == selection,root == threadRoot?.id,!isEditingMessage else { throw CancellationError() }
            let created:ChatChannel
            do { created = try await Self.dispatching(&dispatched) { try await api.initiateEncryptedConversation(plan,owner:owner,users:dispatchUsers,encryption:encryption) } }
            catch let uncertain as ChatEncryptedConversationResponseUnconfirmed {
                if let id = uncertain.candidateChannelID {
                    let updated = try intent.recordingCandidate(id);try encryptedConversationJournal.replaceInScope(intent,with:updated,originalScope:scope);intent = updated
                    if epoch == accountGeneration { pendingEncryptedConversationStarts[intent.id] = intent }
                }
                throw uncertain
            }
            let updated = try intent.recordingCandidate(created.id)
            try encryptedConversationJournal.replaceInScope(intent,with:updated,originalScope:scope);intent = updated
            if epoch == accountGeneration { pendingEncryptedConversationStarts[intent.id] = intent }
            try checkConversationSession(epoch)
            guard keyEpoch == encryptionGeneration,encryptionUnlocked else { throw CancellationError() }
            snapshot = try await quickSwitchSnapshot(checking:encryptedCheck(intent));try checkConversationSession(epoch)
            guard encryptedConversationRecoveryResult(intent,snapshot:snapshot,owner:owner).status == .verified else { throw ChatAPIError.invalidResponse }
            let confirmed = try await quickSwitchSnapshot(checking:encryptedCheck(intent));try checkConversationSession(epoch)
            _ = try await finalEncryptedConversationPreflight(api:api,epoch:epoch,keyEpoch:keyEpoch,owner:owner,plan:plan)
            guard encryptedConversationRecoveryResult(intent,snapshot:confirmed,owner:owner).status == .verified,
                  let route = try matchingEncryptedConversation(members,snapshot:confirmed),route.channel?.id == created.id,
                  origin == selection,root == threadRoot?.id,!isEditingMessage else { throw ChatAPIError.invalidResponse }
            do { try encryptedConversationJournal.remove(intent);pendingEncryptedConversationStarts.removeValue(forKey:intent.id) }
            catch { encryptedConversationRecoveryError = NativeLocalizedStrings.text("Creation is confirmed, but its saved warning could not be cleared. Repair storage and refresh recovery.") }
            applyConversationRoute(route,snapshot:confirmed)
        } catch {
            if dispatched { ChatLog.unconfirmed(error) }
            if !dispatched {
                do { try encryptedConversationJournal.removeUndispatched(intent,originalScope:scope);if epoch == accountGeneration { pendingEncryptedConversationStarts.removeValue(forKey:intent.id) } }
                catch { if epoch == accountGeneration { encryptedConversationRecoveryError = NativeLocalizedStrings.text("No creation request was sent, but its saved receipt could not be cleared.") } }
            }
            guard epoch == accountGeneration else { throw CancellationError() }
            if dispatched { throw ChatTransferError(interfaceKey:"Encrypted conversation creation could not be confirmed. Its request is saved. Check Pending actions before trying again; no automatic retry was made.") }
            throw error
        }
    }
}

extension NativeChatPreviewModel {
    /// A gallery can move on or close while the original remains open.
    func originalWindow(for source: AttachmentSource, style: ChatAppearanceStyle, initialPage: Int = 1) -> NativeOriginalAttachmentWindow? {
        let account = accountGeneration
        let keyEpoch = encryptionGeneration
        let post: ChatPost
        let archiveID: Int64?
        let originalKind: NativeOriginalKind
        let filename: String
        let isReadable: (ChatPost) -> Bool
        let validateSource: (ChatPost) async throws -> Void
        let read: (ChatPost) async throws -> Data
        switch source {
        case .current(let requested):
            guard let selected = attachmentInReader(requested),
                  let channel = channels.first(where: { $0.id == selected.channel_id }),
                  let api = client else { return nil }
            if selected.file_props?.is_image == true { originalKind = .image }
            else if ["file", "vote"].contains(selected.type), documentKind(selected) == .pdf { originalKind = .pdf }
            else { return nil }
            post = selected
            archiveID = nil
            filename = attachmentName(post)
            isReadable = { [weak self] selected in
                guard let self, accountGeneration == account, canReadMessageActionSource(selected),
                      attachmentInReader(selected) != nil,
                      let current = channels.first(where: { $0.id == channel.id }) else { return false }
                return current.encrypted == channel.encrypted && current.channel_key_enc == channel.channel_key_enc
                    && (!channel.encrypted || encryptionGeneration == keyEpoch)
            }
            validateSource = { [weak self] selected in
                guard let self, isReadable(selected) else { throw CancellationError() }
                let fresh: ChatPost?
                if selected.isReply, let root = selected.thread_id {
                    guard let parent = try await api.exactContextPost(channelID: channel.id, postID: root, requiresRoot: true),
                          !parent.hasDeletedSource(in: deletedPostIDs) else { throw ChatAPIError.server(402) }
                    fresh = try await api.threadWindow(channelID: channel.id, rootID: root, postID: selected.id,
                                                       previous: 0, next: 0).first
                } else {
                    fresh = try await api.exactContextPost(channelID: channel.id, postID: selected.id, requiresRoot: true)
                }
                try Task.checkCancellation()
                guard isReadable(selected), let fresh, samePreviewAttachment(selected, fresh),
                      originalKind != .pdf || NativeDocumentKind.forAttachment(fresh.file_props, filename: filename) == .pdf else {
                    throw ChatTransferError(interfaceKey: "The file or its access changed. Refresh and review it again.")
                }
            }
            read = { [weak self] selected in
                try await validateSource(selected)
                guard let self, isReadable(selected) else { throw CancellationError() }
                guard (selected.file_props?.size ?? 0) <= Int64(originalKind.limit + (channel.encrypted ? 40 : 0)) else {
                    throw ChatTransferError(interfaceKey: "This attachment is too large to preview. Save the original to open it.")
                }
                return try await api.documentPreviewData(postID: selected.id, maximumBytes: originalKind.limit,
                                                          decryptionKey: channel.encrypted ? encryption.key(for: channel) : nil)
            }
        case .archive(let kind, let name, let archive, let selected):
            post = selected
            archiveID = archive.id
            filename = archiveFilename(post, archive: archive)
            if isArchiveImage(post, archive: archive) { originalKind = .image }
            else if NativeDocumentKind.forAttachment(post.file_props, filename: filename) == .pdf { originalKind = .pdf }
            else { return nil }
            isReadable = { [weak self] selected in
                guard let self, accountGeneration == account, canOpenArchiveAttachment(selected, archive: archive),
                      !archiveDeletions.pending.contains(where: { $0.archiveID == archive.id }) else { return false }
                return !archive.props.channel.encrypted || encryptionGeneration == keyEpoch
            }
            validateSource = { [weak self] selected in
                guard let self, isReadable(selected) else { throw CancellationError() }
                _ = try await validatedArchiveAttachment(kind: kind, name: name, archive: archive, post: selected,
                                                         expected: account, keyEpoch: keyEpoch)
            }
            read = { [weak self] selected in
                guard let self, isReadable(selected) else { throw CancellationError() }
                return try await archivedAttachmentPreview(kind: kind, name: name, archive: archive, post: selected,
                                                           maximumBytes: originalKind.limit, expectedAccount: account)
            }
        }
        guard isReadable(post) else { return nil }
        if let existing = originalWindows.values.first(where: { $0.archiveID == archiveID && samePreviewAttachment($0.post, post) }) {
            if archiveID == nil { existing.updateSource(post) }
            if originalKind == .pdf { existing.requestedPage = .init(number: initialPage) }
            return existing
        }
        let id = UUID()
        let viewer = NativeOriginalAttachmentWindow(post: post, archiveID: archiveID, filename: filename, style: style,
                                               kind: originalKind, initialPage: initialPage, isReadable: isReadable, validateSource: validateSource, matches: { [weak self] lhs, rhs in
            self?.samePreviewAttachment(lhs, rhs) == true
        }, load: { selected in
            let bytes = try await read(selected)
            guard isReadable(selected) else { throw CancellationError() }
            return try await originalKind.decode(bytes)
        }, didClose: { [weak self] in
            self?.stopWatchingCollection(id)
            self?.originalWindows[id] = nil
        })
        originalWindows[id] = viewer
        if archiveID == nil { watchCollection(id, channelID: post.channel_id) }
        viewer.observe(self)
        viewer.reload()
        return viewer
    }
}
