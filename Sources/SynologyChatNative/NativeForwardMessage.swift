import SwiftUI

struct ChatForwardOrigin:Decodable,Equatable {
    let origin_channel_id:Int64
    let origin_post_id:Int64
    let origin_thread_id:Int64?
    let origin_user_id:Int64
    let origin_create_at:Double?
    let type:String?
    var isReminder:Bool { type == "reminder" && origin_channel_id > 0 && origin_post_id > 0 && origin_user_id > 0 }
    var navigationThreadID:Int64? { origin_thread_id.flatMap{$0 > 0 && $0 != origin_post_id ? $0 : nil} }
    var originDate:Date? { origin_create_at.flatMap{$0.isFinite && $0 >= 0 && $0 < 253402300800000 ? Date(timeIntervalSince1970:$0/1000) : nil} }
}

enum ChatForwardPolicy {
    static func supports(_ post:ChatPost,channel:ChatChannel?,users:[ChatUser]) -> Bool {
        channel.map { source($0) } == true && post.props?.encrypted != true && (post.delete_at ?? 0) == 0
            && ["normal","file","sticker"].contains(post.type) && supportsAuthor(post,users:users)
    }
    /// People and integrations, but not chatbots. Reminders are Synobot posts with
    /// no actions of their own.
    static func supportsAuthor(_ post:ChatPost,users:[ChatUser]) -> Bool {
        post.props?.forward?.isReminder != true
            && users.first(where:{ $0.user_id == post.creator_id }).map { $0.bot_type != "chatbot" } == true
    }
    /// A message can be forwarded out of a bot conversation, but not into one.
    static func source(_ channel:ChatChannel) -> Bool { available(channel,types:["public","private","anonymous","synobot","chatbot"]) }
    static func destination(_ channel:ChatChannel) -> Bool {
        available(channel,types:["public","private","anonymous","synobot"])
    }
    private static func available(_ channel:ChatChannel,types:[String]) -> Bool {
        channel.id > 0 && !channel.encrypted && channel.is_closed != true && channel.is_joined != false
            && (channel.hide_global_at ?? 0) == 0 && types.contains(channel.type)
    }
    static func destination(_ entry:ChatQuickSwitchEntry) -> Bool {
        if let channel = entry.channel { return destination(channel) }
        return entry.person?.canStartConversation == true
    }
    static func sameDestination(_ original:ChatQuickSwitchEntry,_ current:ChatQuickSwitchEntry) -> Bool {
        guard destination(original),destination(current),let a = original.channel,let b = current.channel else { return false }
        return a.id == b.id && a.type == b.type && a.name == b.name && a.encrypted == b.encrypted
            && (a.type != "anonymous" && a.type != "synobot" || original.memberIDs == current.memberIDs)
    }
    static let destinationLimit = 20

    static func retainedDestinations(_ selection: Set<String>, from previous: ChatQuickSwitchSnapshot,
                                     in refreshed: ChatQuickSwitchSnapshot) -> Set<String> {
        guard previous.ownerID == refreshed.ownerID, previous.accountGeneration == refreshed.accountGeneration else { return [] }
        var retained = Set<String>()
        for original in previous.entries where selection.contains(original.id) {
            if original.channel != nil {
                if let current = refreshed.entries.first(where: { $0.id == original.id }),
                   sameDestination(original, current), original.titles == current.titles {
                    retained.insert(current.id)
                }
            } else if let person = original.person {
                // A direct conversation might have been created since the person was selected.
                let matches = refreshed.entries.filter { entry in
                    guard let current = entry.person, current.user_id == person.user_id,
                          current.canStartConversation, current.username == person.username, current.nickname == person.nickname,
                          entry.memberIDs == original.memberIDs, destination(entry) else { return false }
                    return entry.channel == nil || entry.channel?.type == "anonymous"
                }
                if matches.count == 1 { retained.insert(matches[0].id) }
            }
        }
        return retained
    }
    static func sameContent(_ reviewed: ChatPost, _ current: ChatPost) -> Bool {
        guard ChatMessageEditBaseline(reviewed).matches(current), reviewed.props?.forward == current.props?.forward else { return false }
        switch (reviewed.file_props, current.file_props) {
        case (nil, nil): return true
        case let (listed?, fresh?):
            return listed.name == fresh.name && listed.size == fresh.size
                && (listed.id == nil || listed.id == fresh.id)
                && (listed.mediaType == nil || listed.mediaType == fresh.mediaType)
                && (listed.image == nil || listed.image == fresh.image)
                && (listed.is_image == true) == (fresh.is_image == true)
                && (listed.is_snippet == true) == (fresh.is_snippet == true)
        default: return false
        }
    }
    static func receipt(_ value:ChatPost,source:ChatPost,channelID:Int64,userID:Int64,previous:Set<Int64>) -> Bool {
        value.id != source.id && !previous.contains(value.id) && value.channel_id == channelID
            && value.creator_id == userID && !value.isReply && (value.delete_at ?? 0) == 0
            && value.type == source.type && value.message.utf8.elementsEqual(source.message.utf8)
            && value.file_props?.name == source.file_props?.name && value.file_props?.size == source.file_props?.size
            && value.props?.forward?.origin_post_id == source.id
            && value.props?.forward?.origin_channel_id == source.channel_id
            && value.props?.forward?.origin_user_id == source.creator_id
    }
}

struct NativeForwardFailure:LocalizedError {
    let uncertain:Bool
    let message:String
    var errorDescription:String? { message }
}

struct NativeForwardMessageView:View {
    @ObservedObject var model:NativeChatPreviewModel
    let post:ChatPost
    init(model:NativeChatPreviewModel,post:ChatPost) {
        self.model = model
        self.post = post
    }
    @Environment(\.dismiss) private var dismiss
    @State private var selection:Set<String> = []
    @State private var snapshot:ChatQuickSwitchSnapshot?
    @State private var loading = false
    @State private var refreshFailed = false
    @State private var showRecovery = false
    @State private var query = ""
    @State private var busy = false
    @State private var uncertain = false
    @State private var failure:String?
    @State private var confirmed:[ChatPost] = []
    @State private var task:Task<Void,Never>?
    @State private var session = -1
    @State private var workOwner = UUID()
#if DEBUG
    private var renderingSnapshot = false
    static func renderFixture(model:NativeChatPreviewModel,post:ChatPost,snapshot:ChatQuickSwitchSnapshot,selection:Set<String> = [],uncertain:Bool = false) -> Self {
        var view = Self(model:model,post:post)
        view._snapshot = State(initialValue:snapshot);view.renderingSnapshot = true
        view._selection = State(initialValue:selection);view._uncertain = State(initialValue:uncertain)
        return view
    }
#endif
    private var destinations:[ChatQuickSwitchEntry] {
        (snapshot?.entries ?? []).filter {
            ChatForwardPolicy.destination($0) && (query.isEmpty || $0.title(in: model.nameFormat).matchesName(query) || $0.score(query) > 0)
        }.sorted { $0.title(in: model.nameFormat).localizedCaseInsensitiveCompare($1.title(in: model.nameFormat)) == .orderedAscending }
    }
    private var selectedEntries: [ChatQuickSwitchEntry] {
        (snapshot?.entries ?? []).filter { selection.contains($0.id) }
            .sorted { $0.title(in: model.nameFormat).localizedCaseInsensitiveCompare($1.title(in: model.nameFormat)) == .orderedAscending }
    }
    private var selectionLocked: Bool { busy || uncertain || loading || refreshFailed }

    private var needsReview:Bool { model.forwardRecoveryError != nil || model.pendingForwards.values.contains { $0.sourceID == post.id && $0.sourceChannelID == post.channel_id } }
    var body:some View {
        VStack(spacing:0) {
            HStack {
                Label("Forward message",systemImage:"arrowshape.turn.up.right").labelStyle(NativeDialogTitleStyle()).nativeDialogTitle()
                Spacer()
                Button { dismiss() } label: { Image(systemName:"xmark") }.accessibilityLabel("Close forwarding").keyboardShortcut(.cancelAction).disabled(busy)
            }.nativeDialogBar().buttonStyle(NativeToolbarButtonStyle())
            Divider().overlay(NativeChatColors.separator)
            NativeWaitingNotificationNotice(model:model)
            VStack(alignment:.leading,spacing:10) {
                Text("From \(model.names[post.creator_id] ?? "a member")").font(.nativeDetail).foregroundColor(NativeChatColors.muted)
                NativeCappedMessage(height:150) { NativeMessageSummary(post:post,model:model,hashtagAction:.inactive,offersFileActions:false,maximumImageWidth:180) }
            }.frame(maxWidth:.infinity,alignment:.leading).padding(16).background(NativeChatColors.surface).clipShape(RoundedRectangle(cornerRadius:12)).padding(20)
            if needsReview,!busy {
                HStack { Text("A saved forwarding operation needs review.").font(.nativeInterface).foregroundColor(NativeChatColors.warning);Spacer();Button("Review pending actions") { showRecovery = true } }.padding(.horizontal,20).padding(.bottom,12)
            }
            if confirmed.isEmpty {
                TextField("Find a destination",text:$query).textFieldStyle(.nativeDialog).accessibilityLabel("Find forwarding destination").padding(.horizontal,20).disabled(busy || uncertain)
                ScrollView {
                    LazyVStack(spacing:4) {
                        if loading { ProgressView("Loading destinations…").padding() }
                        ForEach(destinations) { entry in
                            Toggle(isOn: Binding(get: { selection.contains(entry.id) }, set: { checked in
                                guard !selectionLocked else { return }
                                if !checked { selection.remove(entry.id) }
                                else if selection.count < ChatForwardPolicy.destinationLimit { selection.insert(entry.id) }
                            })) {
                                HStack {
                                    if let person = entry.person {
                                        NativeUserAvatar(avatars: model.avatars, user: person, name: entry.title(in: model.nameFormat), size: 30)
                                    } else { NativeChatAvatar(name:entry.title(in: model.nameFormat),size:30) }
                                    VStack(alignment:.leading,spacing:3) {
                                        Text(entry.title(in: model.nameFormat))
                                        Text(entry.channel == nil ? "New direct conversation" : entry.channel?.id == post.channel_id ? "This conversation" : entry.subtitle)
                                            .font(.nativeDetail).foregroundColor(NativeChatColors.muted)
                                    }
                                    Spacer()
                                }
                            }.toggleStyle(.checkbox).padding(10).background(selection.contains(entry.id) ? NativeChatColors.selected : Color.clear).clipShape(RoundedRectangle(cornerRadius:8)).disabled(selectionLocked || (selection.count >= ChatForwardPolicy.destinationLimit && !selection.contains(entry.id)))
                        }
                        if !loading, destinations.isEmpty { Text("No matching destinations").foregroundColor(NativeChatColors.muted).padding() }
                    }.padding(20)
                }.frame(minHeight:180,maxHeight:.infinity)
                HStack(alignment: .center, spacing: 12) {
                    if !selection.isEmpty {
                        Menu(NativeLocalizedStrings.integer("%lld selected", Int64(selection.count))) {
                            ForEach(selectedEntries) { entry in
                                Button(NativeLocalizedStrings.object("Remove %@", entry.title(in: model.nameFormat))) {
                                    selection.remove(entry.id)
                                }
                            }
                        }.fixedSize().disabled(busy || uncertain || loading)
                    }
                    Text("Choose up to 20 destinations. New direct conversations start when you forward. Encrypted conversations and bots are unavailable.")
                        .font(.nativeDetail).foregroundColor(NativeChatColors.muted).fixedSize(horizontal:false,vertical:true)
                }.frame(maxWidth:.infinity,alignment:.leading).padding(.horizontal,20)

            } else {
                Label(NativeLocalizedStrings.count("Forwarded to %lld conversations",Int64(confirmed.count)),systemImage:"checkmark.circle.fill").foregroundColor(NativeChatColors.success).padding(20)
                Spacer()
            }
            if snapshot?.isIncomplete == true { NativeIncompleteDestinationsNotice().padding(.horizontal,20) }
            if let failure { Text(failure).font(.nativeInterface).foregroundColor(NativeChatColors.warning).frame(maxWidth:.infinity,alignment:.leading).padding(.horizontal,20).padding(.top,8) }
            HStack {
                if busy { ProgressView().controlSize(.small);Button("Stop waiting") { task?.cancel();busy = false;uncertain = true;failure = "Delivery may have occurred. Check each selected conversation before forwarding again." }.buttonStyle(NativeDialogButtonStyle()) }
                if !busy,!uncertain,confirmed.isEmpty { Button("Refresh destinations") { load() }.disabled(loading).buttonStyle(NativeDialogButtonStyle()) }
                Spacer()
                if !confirmed.isEmpty {
                    Button("Done") { dismiss() }
                    if confirmed.count == 1,let first = confirmed.first {
                        Button("Open conversation") {
                            if model.leaveUnfinishedWork(owner: workOwner, by: { model.navigateToMessage(channelID: first.channel_id, postID: first.id) }) {
                                dismiss()
                            }
                        }.buttonStyle(NativeSendButtonStyle()).disabled(model.isEditingMessage)
                    }
                } else if uncertain {
                    Button("Close and check conversations") { dismiss() }.buttonStyle(NativeSendButtonStyle())
                } else {
                    Button(busy ? NativeLocalizedStrings.text("Forwarding…") : selection.isEmpty ? NativeLocalizedStrings.text("Forward") : NativeLocalizedStrings.integer("Forward to %lld",Int64(selection.count))) { submit() }.buttonStyle(NativeSendButtonStyle()).keyboardShortcut(.return,modifiers:.command).disabled(selectionLocked || needsReview || snapshot == nil || selection.isEmpty || selection.count > ChatForwardPolicy.destinationLimit || !model.canForward(post))
                }
            }.padding(20)
        }.frame(width:620,height:650).foregroundColor(NativeChatColors.text).background(NativeChatColors.canvas).nativeChatAppearance().tint(NativeChatColors.accent).interactiveDismissDisabled(busy)
            // An unconfirmed forward must stay on screen until its warning has been read.
            .modifier(NativeUnfinishedWorkTracking(model:model,work:busy ? .submission : uncertain ? .openEditor : !selection.isEmpty && confirmed.isEmpty ? .openEditor : nil,owner:workOwner))
            .sheet(isPresented:$showRecovery) { NativePendingChannelActionsView(model:model) }
            .onAppear { session = model.pollSessionGeneration;model.conversationLibraryVisible = true;load() }
            .onDisappear { task?.cancel();task = nil;model.conversationLibraryVisible = false }
            .onChange(of:model.connected) { if !$0 { dismiss() } }
            .onChange(of:model.pollSessionGeneration) { if $0 != session { dismiss() } }
            .onChange(of:model.selection) { if $0 != post.channel_id { dismiss() } }
            .onChange(of:model.channels) { _ in if model.channels.first(where:{ $0.id == post.channel_id })?.encrypted != false { dismiss() } }
    }
    private func load() {
#if DEBUG
        if renderingSnapshot { return }
#endif
        guard !busy,!loading,!uncertain else { return }
        loading = true;failure = nil
        task = Task { @MainActor in
            defer { loading = false }
            do {
                let value = try await model.loadQuickSwitcher();try Task.checkCancellation()
                guard session == model.pollSessionGeneration else { return }
                if let previous = snapshot {
                    let retained = ChatForwardPolicy.retainedDestinations(selection, from: previous, in: value)
                    if retained.count < selection.count {
                        failure = NativeLocalizedStrings.text("Destinations that changed or became unavailable were removed from your selection.")
                    }
                    selection = retained
                }
                snapshot = value
                refreshFailed = false
            } catch {
                if !Task.isCancelled {
                    refreshFailed = true
                    failure = "Could not load forwarding destinations. Refresh to try again."
                }
            }
        }
    }
    static func stoppedMessage(byPerson:Bool,startsConversation:Bool)->String {
        NativeLocalizedStrings.text(byPerson ? "Stopped. No message was forwarded." : "No message was forwarded because the connection was interrupted. Try again.")
            + (startsConversation ? " " + NativeLocalizedStrings.text("A new conversation may have been created.") : "")
    }
    private func submit() {
        guard let snapshot, !selectionLocked, !needsReview, !selection.isEmpty,
              selection.count <= ChatForwardPolicy.destinationLimit, model.canForward(post) else { return }
        busy = true;failure = nil
        let targets = selection
        task = Task { @MainActor in
            defer { busy = false }
            // "Stop waiting" may come too late. A confirmed forward is then shown as confirmed.
            do { confirmed = try await model.forwardMessage(post,to:targets,reviewed:snapshot);uncertain = false;failure = nil }
            catch is CancellationError {
                // The store reports everything that was sent in another way.
                guard session == model.pollSessionGeneration else { return }
                uncertain = false;failure = Self.stoppedMessage(byPerson:Task.isCancelled,startsConversation:snapshot.entries.contains { targets.contains($0.id) && $0.channel == nil })
            }
            catch { failure = error.localizedDescription;uncertain = (error as? NativeForwardFailure)?.uncertain ?? false }
        }
    }
}
