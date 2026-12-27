import Foundation

/// Messages the server never confirmed, by the composer that still holds their text.
struct NativeDeliveryChecks: Equatable {
    struct Place: Hashable {
        let channelID: Int64
        let rootID: Int64?
    }
    struct Attempt: Equatable, Codable {
        let text: String
        /// The newest message known in that conversation when the request left.
        let after: Int64
        let sentAt: Date
        /// The newest messages were loaded then, so a higher number alone proves that a message is newer.
        var knewLatest = false
        /// The person was told that newer text follows this one, and may now send both.
        var warned = false

        /// The server has no key for a request, so only the user's own newer message with exactly this text counts.
        func isAnswered(by post: ChatPost, text posted: String, userID: Int64?) -> Bool {
            guard let userID, post.creator_id == userID, post.type == "normal", post.id > after, (post.delete_at ?? 0) == 0,
                  // An older message can still load later. Allow for a small difference between the two clocks.
                  knewLatest || post.date > sentAt.addingTimeInterval(-120) else { return false }
            return ChatMessageText.outgoing(posted).utf8.elementsEqual(ChatMessageText.outgoing(text).utf8)
        }
        /// Formatting, added text and small corrections still leave text that may already be in the conversation.
        func isHeld(in draft: String) -> Bool {
            let sent = ChatMessageText.outgoing(text), now = ChatMessageText.outgoing(draft)
            if now.contains(sent) { return true }
            let start = zip(now, sent).prefix { $0 == $1 }.count
            let end = zip(now.reversed(), sent.reversed()).prefix { $0 == $1 }.count
            return (start + end) * 2 >= sent.count
        }
    }

    private(set) var attempts: [Place: Attempt] = [:]
    private var newestDelivered: [Int64: Int64] = [:]

    func needsCheck(channelID: Int64?, rootID: Int64? = nil) -> Bool {
        channelID.map { attempts[Place(channelID: $0, rootID: rootID)] != nil } ?? false
    }
    /// Text put back in front of newer text would go out a second time with the next Return.
    /// The first attempt is refused. Sending the returned text alone is a clear choice and needs no warning.
    mutating func asksBeforeSending(_ text: String, at place: Place) -> Bool {
        guard let attempt = attempts[place], !attempt.warned, text.hasPrefix(attempt.text),
              ChatMessageText.outgoing(text) != ChatMessageText.outgoing(attempt.text) else { return false }
        attempts[place]?.warned = true
        return true
    }
    mutating func add(_ attempt: Attempt, to place: Place) { attempts[place] = attempt }
    mutating func remove(_ place: Place) { attempts[place] = nil }
    mutating func noteDelivered(_ post: ChatPost) {
        newestDelivered[post.channel_id] = max(newestDelivered[post.channel_id] ?? 0, post.id)
    }
    func newestDelivered(channelID: Int64) -> Int64 { newestDelivered[channelID] ?? 0 }
}

extension NativeChatPreviewModel {
    /// For the main composer of the open conversation.
    var needsDeliveryCheck: Bool { deliveryChecks.needsCheck(channelID: selection) }
    /// For the composer of the open thread.
    var replyNeedsDeliveryCheck: Bool {
        threadRoot.map { deliveryChecks.needsCheck(channelID: $0.channel_id, rootID: $0.id) } ?? false
    }

    func deliveryAttempt(_ message: PendingMessage) -> NativeDeliveryChecks.Attempt {
        let loaded = (posts + replies).lazy.filter { $0.channel_id == message.channelID }.map(\.id).max() ?? 0
        let knewLatest = message.rootID.map {
            threadRoot?.id == $0 && !replies.isEmpty && !loadingThread && !threadViewingContext && !canLoadNewerReplies
        } ?? (selection == message.channelID && posts.last?.channel_id == message.channelID && !loadingHistory && !refreshFailed && !pageEndsEarly)
        return .init(text: message.text, after: max(loaded, deliveryChecks.newestDelivered(channelID: message.channelID)), sentAt: Date(),
                     knewLatest: knewLatest)
    }

    /// Call after the text is back in its composer.
    func noteUnconfirmedDelivery(_ attempt: NativeDeliveryChecks.Attempt, channelID: Int64, rootID: Int64?) {
        deliveryChecks.add(attempt, to: .init(channelID: channelID, rootID: rootID))
        // The message can arrive over the live connection before its own request fails.
        noteDeliveredMessages(in: rootID == nil ? posts : replies)
    }

    /// The doubt about text that left as a caption, as long as the text to put back still contains it.
    func deliveryDoubt(of batch: NativeAttachmentBatch, in text: String) -> NativeDeliveryChecks.Attempt? {
        batch.takenAttempt.flatMap { $0.isHeld(in: text) ? $0 : nil }
    }

    /// The warning lasts only while its composer still holds that text. Sending again empties the composer too.
    func reviewDeliveryChecks(current: [Int64: String], inThreads: Bool) {
        for (place, attempt) in deliveryChecks.attempts where (place.rootID != nil) == inThreads {
            let draft = current[place.rootID ?? place.channelID] ?? ""
            if draft.isEmpty || !attempt.isHeld(in: draft) { deliveryChecks.remove(place) }
        }
    }

    /// A message that did arrive leaves the composer as a confirmed one does. Text changed since then
    /// stays with its warning, because part of it is already in the conversation.
    func noteDeliveredMessages(in loaded: [ChatPost]) {
        guard !deliveryChecks.attempts.isEmpty else { return }
        for (place, attempt) in deliveryChecks.attempts {
            let draft = (place.rootID.map { threadDrafts[$0] } ?? drafts[place.channelID]) ?? ""
            // Text typed after the failed message follows it on a new line, and stays.
            let rest: String
            if draft.utf8.elementsEqual(attempt.text.utf8) { rest = "" }
            else if draft.utf8.starts(with: (attempt.text + "\n").utf8) { rest = String(decoding: draft.utf8.dropFirst(attempt.text.utf8.count + 1), as: UTF8.self) }
            else { continue }
            guard shownPost(answering: attempt, at: place, in: loaded) != nil else { continue }
            deliveryChecks.remove(place)
            if let rootID = place.rootID { threadDrafts[rootID] = rest } else { drafts[place.channelID] = rest }
            if let error, Self.unconfirmedDeliveryNotices.contains(error) { self.error = nil }
            // Another unsent text can be waiting in the same composer, with a notice of its own.
            removeNotices(Set(textNotices(at: place).filter { notice in rest.isEmpty || Self.unconfirmedDeliveryNotices.contains { notice.text.hasSuffix($0) } }.map(\.id)))
        }
    }
    func shownPost(answering attempt: NativeDeliveryChecks.Attempt, at place: NativeDeliveryChecks.Place, in loaded: [ChatPost]? = nil) -> ChatPost? {
        (loaded ?? (place.rootID == nil ? posts : replies)).first { post in
            post.channel_id == place.channelID && (post.isReply ? post.thread_id : nil) == place.rootID
                && attempt.isAnswered(by: post, text: messageText(post), userID: userID)
        }
    }
    static var unconfirmedDeliveryNotices: [String] {
        ["Delivery could not be confirmed. Your draft is kept. Check recent messages before sending it again.",
         "Reply delivery could not be confirmed. Your draft is kept; check the thread before sending again."]
    }
}
