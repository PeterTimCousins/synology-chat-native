#if DEBUG
import Foundation

/// Read-only private preview checks. Print check results without NAS content or session details.
@MainActor enum ChatOwnReadProbe {
    static func rememberedPeterSession() async throws -> ChatSession {
        guard NativeChatAppConfiguration.allowsPrivateSignInFile else { throw ChatAPIError.unsupportedAPI }
        let credentials = try await NativePrivateSignInFile.read()
        guard credentials.username == (try ChatLiveTestAccount.username()) else { throw ChatAPIError.invalidResponse }
        let login = try await NativePrivateSignInSession.signIn(credentials,otp:"",authenticate:{ _,_ in
            // An expired session ends this unattended check without starting a login challenge.
            print("The remembered session has expired. Open Chat Native Preview once and sign in, then run this check again.")
            throw ChatAPIError.connection
        })
        return login.account.session
    }

    static func rememberedPeterClient() async throws -> ChatAPIClient {
        let api = try ChatAPIClient(session: try await rememberedPeterSession())
        try await api.discover()
        return api
    }

    static func verifiedPeterPair(_ api: ChatAPIClient) async throws -> ([ChatChannel], [Int64]) {
        let users = try await api.users(), channels = try await api.channels()
        let members = try await api.members(channelID: 93)
        let target = try ChatPeterProbeTarget.resolve(username: try ChatLiveTestAccount.username(), users: users, channels: channels, members: members)
        guard target.ownerID == 10 else { throw ChatAPIError.invalidResponse }
        return (channels, members)
    }

    static func checkReminder() async -> Bool {
        var stage = "remembered preview session"
        do {
            let api = try await rememberedPeterClient()
            stage = "own-account conversation membership"
            let (channels, _) = try await verifiedPeterPair(api)
            let spaces = channels.filter { $0.type == "synobot" && $0.creator_id == 10 }
            guard spaces.count == 1, spaces[0].id == 10,
                  try await api.members(channelID: 10) == [10] else { throw ChatAPIError.invalidResponse }
            stage = "existing personal reminder"
            let copy = try await api.post(channelID: 10, postID: 42949673051)
            guard copy.creator_id == 1, let origin = copy.props?.forward, origin.isReminder,
                  origin.origin_channel_id == 93, origin.origin_user_id == 10, origin.origin_post_id == 399431958766,
                  origin.navigationThreadID == nil else { throw ChatAPIError.invalidResponse }

            stage = "open original message"
            let policy = ChatOwnEditProbePolicy(role: .model)
            policy.forbidWrites()
            api.debugRequestGuard = { try policy.check($0) }
            let model = NativeChatPreviewModel(client: api, restoreNotificationPreference: false)
            model.connected = true
            model.channels = channels.filter { $0.id == 10 || $0.id == 93 }
            model.selection = 10
            model.posts = [copy]
            guard model.canOpenReminderSource(copy) else { throw ChatAPIError.invalidResponse }
            model.openReminderSource(copy)
            guard model.selection == 93 else { throw ChatAPIError.invalidResponse }
            model.loadSelection()
            await model.historyTask?.value
            guard model.scrollPostID == origin.origin_post_id, model.threadRoot == nil,
                  model.posts.contains(where: { $0.id == origin.origin_post_id && $0.creator_id == 10
                      && $0.message == "Native scheduled delivery test — Peter." }),
                  policy.snapshot().rejectedCount == 0 else { throw ChatAPIError.invalidResponse }
            print("Verified the existing My Space reminder opened the exact original message in the conversation between Peter’s two accounts.")
            return true
        } catch {
            print("Reminder read check stopped at " + stage + ".")
            return false
        }
    }

    static func checkThreads() async -> Bool {
        let channel: Int64 = 93
        var stage = "remembered preview session"
        do {
            let api = try await rememberedPeterClient()
            stage = "membership of the two Peter-owned accounts"
            let (channels, members) = try await verifiedPeterPair(api)
            let subscriptions = channels.first { $0.id == channel }?.subscribes.map(Set.init)
            stage = "followed thread collection"
            let store = NativeThreadsStore()
            store.load(channelIDs: [channel]) { id, offset in try await api.threadCollection(channelID: id, offset: offset) }
            await store.task?.value
            guard store.failures.isEmpty else { throw ChatAPIError.invalidResponse }
            var previews = 0
            var precedingCursors = 0
            var verifiedStarts = 0
            var verifiedSecondReplies = 0
            let followed = store.entries.filter { subscriptions?.contains($0.id) != false }
            for entry in followed {
                stage = "current root and reply count"
                let root = try await api.post(channelID: channel, postID: entry.id)
                guard members.contains(root.creator_id), root.message == entry.root.message,
                      root.comment_count == entry.root.comment_count else { throw ChatAPIError.invalidResponse }
                stage = "latest reply preview"
                let replies = try await api.threadPosts(channelID: channel, rootID: root.id)
                guard replies.allSatisfy({ $0.channel_id == channel && ($0.id == root.id || $0.thread_id == root.id) }) else {
                    throw ChatAPIError.invalidResponse
                }
                let ordered = replies.filter(\.isReply).sorted { $0.id < $1.id }
                if ordered.count < 30, let first = ordered.first {
                    stage = "earliest reply in a complete thread"
                    let start = try await api.threadWindow(channelID: channel, rootID: root.id, postID: first.id, previous: 30, next: 0)
                    guard start.allSatisfy({ $0.id == first.id }) else { throw ChatAPIError.invalidResponse }
                    verifiedStarts += 1
                    if ordered.count >= 2 {
                        stage = "earlier page from the second reply"
                        let second = ordered[1].id
                        let earlier = try await api.threadWindow(channelID: channel, rootID: root.id, postID: second, previous: 30, next: 0)
                        guard earlier.filter({ $0.id < second }).map(\.id) == [first.id] else { throw ChatAPIError.invalidResponse }
                        verifiedSecondReplies += 1
                    }
                }
                let latest = replies.filter { $0.isReply && ($0.delete_at ?? 0) == 0 }.max { $0.id < $1.id }
                guard entry.latest?.id == latest?.id, entry.latest?.message == latest?.message else { throw ChatAPIError.invalidResponse }
                if let latest {
                    previews += 1
                    stage = "thread page after the latest reply"
                    let end = try await api.threadWindow(channelID: channel, rootID: root.id, postID: latest.id, previous: 30, next: 1)
                    guard end.contains(where: { $0.id == latest.id }), !end.contains(where: { $0.id > latest.id }) else { throw ChatAPIError.invalidResponse }
                    if let previous = replies.filter({ $0.isReply && ($0.delete_at ?? 0) == 0 && $0.id < latest.id }).max(by: { $0.id < $1.id }) {
                        stage = "thread page before the latest reply"
                        let earlier = try await api.threadWindow(channelID: channel, rootID: root.id, postID: previous.id, previous: 30, next: 1)
                        guard earlier.contains(where: { $0.id == latest.id }) else { throw ChatAPIError.invalidResponse }
                        precedingCursors += 1
                    }
                }
            }
            stage = "refresh an existing thread image in Files"
            guard let conversation = channels.first(where: { $0.id == channel }) else { throw ChatAPIError.invalidResponse }
            try await checkThreadFile(api, conversation: conversation)
            stage = "direct conversation mention choices"
            let model = NativeChatPreviewModel(client: api, restoreNotificationPreference: false, notificationDefaults: nil)
            model.connected = true
            model.channels = [conversation]
            model.selection = channel
            let choices = try await model.mentionChoices(channelID: channel)
            let inConversation = choices.filter { !$0.outsideConversation }
            guard Set(inConversation.map(\.id)) == Set(members.map { "@u:\($0)" }),
                  inConversation.count == members.count, Set(choices.map(\.id)).count == choices.count else { throw ChatAPIError.invalidResponse }
            print("Verified both member choices in the grouped direct conversation mention directory using the remembered preview session.")
            print("Verified " + String(followed.count) + " followed roots and " + String(previews) + " latest reply previews in the conversation between Peter’s two accounts.")
            print("Verified the forward boundary at \(previews) latest replies and \(precedingCursors) preceding replies.")
            print("Verified the backward boundary in \(verifiedStarts) short threads and paged back from \(verifiedSecondReplies) second replies.")
            return true
        } catch {
            print("Thread read check stopped at " + stage + ".")
            return false
        }
    }

    /// Use the existing 35 KB test PNG sent from Peter's account in a thread.
    private static func checkThreadFile(_ api: ChatAPIClient, conversation: ChatChannel) async throws {
        var options = ChatLibraryFileOptions()
        options.category = .images
        let page = try await api.conversationFiles(channelID: conversation.id, query: "", offset: 0, options: options)
        let matches = page.search_results.filter {
            $0.channel_id == conversation.id && $0.creator_id == 10 && $0.isReply && ($0.delete_at ?? 0) == 0
                && $0.file_props?.is_image == true && $0.file_props?.size == 35_415
                && $0.file_props?.name?.lowercased().hasSuffix(".png") == true
        }
        guard matches.count == 1, let file = matches.first, let rootID = file.thread_id else { throw ChatAPIError.invalidResponse }
        let model = NativeChatPreviewModel(client: api, restoreNotificationPreference: false, notificationDefaults: nil)
        model.connected = true
        model.channels = [conversation]
        model.selection = conversation.id
        model.openLibraryImage(file, context: [file])
        await model.imageViewerTask?.value
        model.viewOriginalImage()
        await model.imageViewerTask?.value
        guard model.imageViewerOriginal, let decoded = model.imageViewerImage else { throw ChatAPIError.invalidResponse }
        // The model only needs Post/list on this conversation for this refresh.
        var exactReads: [Int64] = []
        api.debugRequestGuard = { request in
            var form = URLComponents()
            guard let body = request.httpBody, let encoded = String(data: body, encoding: .utf8) else { throw ChatAPIError.invalidResponse }
            form.percentEncodedQuery = encoded
            let fields = Dictionary((form.queryItems ?? []).map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { first,_ in first })
            guard fields["api"] == "SYNO.Chat.Post", fields["method"] == "list",
                  fields["channel_id"] == String(conversation.id) else { throw ChatAPIError.unsupportedAPI }
            if fields["prev_count"] == "0", fields["next_count"] == "0", let id = fields["post_id"].flatMap(Int64.init) {
                exactReads.append(id)
            }
        }
        defer { api.debugRequestGuard = nil }
        model.refreshMessages()
        await model.historyTask?.value
        guard exactReads == [rootID, file.id], model.error == nil, model.imageViewerImage === decoded, model.imageViewerOriginal,
              model.imageViewerPost?.id == file.id, model.imageViewerPost?.thread_id == rootID else {
            throw ChatAPIError.invalidResponse
        }
        print("Verified the original thread PNG stayed open in Files after checking its parent and reply on the NAS.")
    }

    static func checkArchive() async -> Bool {
        let name = "Peter-Native-Archive-test"
        var stage = "remembered preview session"
        do {
            let api = try await rememberedPeterClient()
            stage = "self-only archive membership"
            let membership = try await api.members(channelID:97)
            guard membership == [10] else { throw ChatAPIError.invalidResponse }
            let periods = try await api.archives(kind:.private,name:name)
            guard let archive = periods.first(where:{ $0.id == 26 }), archive.isReadable,
                  archive.props.channel.id == 97, archive.props.channel.name == name,
                  !archive.props.channel.encrypted else { throw ChatAPIError.invalidResponse }

            stage = "known image pair"
            let posts = try await api.archivePosts(archive)
            let images = posts.filter { $0.file_props?.is_image == true }
            guard images.map({ $0.file_props?.name }) == ["synthetic-archive-b.png","synthetic-archive-a.png"],
                  images.allSatisfy({ $0.creator_id == 10 && !$0.isReply }) else { throw ChatAPIError.invalidResponse }
            let first = images[0], second = images[1]
            stage = "forward archive page"
            let newer = try await api.archivePosts(archive,anchor:first.id,direction:.newer)
            guard newer.filter({ $0.file_props?.is_image == true }).map(\.id) == [second.id] else { throw ChatAPIError.invalidResponse }
            stage = "reverse archive page"
            let older = try await api.archivePosts(archive,anchor:second.id,direction:.older)
            guard older.filter({ $0.file_props?.is_image == true }).map(\.id) == [first.id] else { throw ChatAPIError.invalidResponse }
            stage = "source lookup and gallery end"
            let source = try await api.archiveContext(archive,postID:second.id,exact:true)
            let end = try await api.archivePosts(archive,anchor:second.id,direction:.newer)
            guard source.contains(where:{ $0.id == second.id && $0.file_props?.name == second.file_props?.name }),
                  !end.contains(where:{ $0.file_props?.is_image == true }) else { throw ChatAPIError.invalidResponse }
            stage = "archive Files collection and image previews"
            let files = try await api.searchArchives(scopes:[archive],query:"",collection:.files)
            for image in images {
                guard let match = files.matches.first(where:{ $0.post.id == image.id }),
                      match.archive.hasSameContentScope(as:archive), match.post.creator_id == 10,
                      match.post.file_props?.name == image.file_props?.name,
                      let size = image.file_props?.size, size > 0, size <= 32 * 1024 * 1024 else {
                    throw ChatAPIError.invalidResponse
                }
                let data = try await api.documentPreviewData(postID:image.id,maximumBytes:Int(size))
                guard data.count == size, data.starts(with:[137,80,78,71,13,10,26,10]),
                      let display = NativeViewerImage.decodeForDisplay(data,original:true), display.frameCount == 1,
                      display.image.size.width > 0, display.image.size.height > 0 else { throw ChatAPIError.invalidResponse }
            }
            print("Remembered Peter session. Self-only archive 26. Verified both images in Files, decoded both originals, checked forward and reverse pages, exact source, and end of gallery.")
            return true
        } catch {
            print("Archive read check stopped at " + stage + ".")
            return false
        }
    }

    /// Two sockets on Peter's own session. One types in the conversation between
    /// Peter's two accounts and the other must see it start and stop. No message is sent.
    static func checkTyping() async -> Bool {
        var stage = "remembered preview session"
        var sockets: [(ChatLiveConnection, Bool)] = []
        do {
            let session = try await rememberedPeterSession()
            let api = try ChatAPIClient(session: session)
            try await api.discover()
            stage = "own-account conversation membership"
            _ = try await verifiedPeterPair(api)
            let settings = try await api.displaySettings()
            print("Policy: notify=\(settings.policy.notifyType ?? "unknown") encryption=\(settings.policy.allowEncryption.map(String.init) ?? "unknown") nicknames=\(settings.policy.notificationUsesNickname.map(String.init) ?? "unknown") jitsi=\(settings.policy.allowCustomJitsi.map(String.init) ?? "unknown") guests=\(settings.policy.allowGuest.map(String.init) ?? "unknown").")
            let people = try await api.users()
            print("Directory status values: \(Set(people.map { $0.status ?? "missing" }).sorted()); disabled \(people.filter { $0.is_disabled == true }.count); bots \(people.filter { $0.type == "bot" }.count).")
            stage = "live connections"
            let version = try await api.runtimeVersion()
            var seen: [ChatTypingStatus] = []
            var names: Set<String> = []
            for index in 0..<2 {
                let socket = ChatLiveConnection(session: session, version: version)
                if index == 1 {
                    socket.onEvent = { event in
                        let event = event.normalized
                        names.insert(event.name)
                        if let status = ChatTypingStatus(event), status.channelID == 93 { seen.append(status) }
                    }
                }
                sockets.append((socket, false))
                socket.start()
                for _ in 0..<100 where socket.connectionID == nil { try await Task.sleep(nanoseconds: 100_000_000) }
                guard let id = socket.connectionID else { throw ChatAPIError.connection }
                try await api.enterChannel(93, connectionID: id)
                sockets[index].1 = true
            }
            stage = "typing start"
            guard sockets[0].0.sendTyping(.typing(thread: 0)) else { throw ChatAPIError.connection }
            for _ in 0..<50 where seen.isEmpty { try await Task.sleep(nanoseconds: 100_000_000) }
            print("Typing events after start: \(seen.count); reports this account in the main conversation: \(seen.contains { $0.users[0] == [10] }).")
            let started = seen.contains { $0.users[0] == [10] }
            stage = "typing stop"
            let before = seen.count
            sockets[0].0.sendTyping(.clear)
            for _ in 0..<50 where seen.count == before { try await Task.sleep(nanoseconds: 100_000_000) }
            let stopped = seen.count > before && seen.last?.users.isEmpty == true
            print("Typing cleared: \(stopped). Event names seen: \(names.sorted()).")
            for (socket, entered) in sockets {
                if entered, let id = socket.connectionID { try? await api.leaveChannel(connectionID: id) }
                socket.stop()
            }
            return started && stopped
        } catch {
            for (socket, _) in sockets { socket.stop() }
            print("Typing check stopped at " + stage + ".")
            return false
        }
    }
}
#endif
