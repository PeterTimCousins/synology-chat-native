import Foundation

extension MemberList {
    /// People whose saved key no longer opens the conversation, usually after they reset their encryption.
    var withoutAccess: Set<Int64> { Set(broken_user_ids ?? []).intersection(user_ids) }
}

extension ChatChannel {
    var supportsAccessRecovery: Bool {
        id > 1 && encrypted && ["private", "anonymous"].contains(type) && is_joined == true && is_closed != true && (hide_global_at ?? 0) == 0
    }
}

extension ChatAPIClient {
    /// Saves the conversation's existing key again, sealed for one member's current public key.
    func rescueMember(userID: Int64, channel: ChatChannel, envelope: String) async throws {
        guard userID > 0, channel.supportsAccessRecovery, try ChatContentCrypto.decodeBase64(envelope).count == 92 else { throw ChatAPIError.invalidResponse }
        try await callVoid(api: "SYNO.Chat.Channel", method: "rescue", version: 2,
                           parameters: ["user_id": .integer(userID), "channel_id": .integer(channel.id), "channel_key_enc": .string(envelope)])
    }
}

/// The server allows at most nine people in a conversation. Larger groups need a channel.
enum ChatConversationLimit {
    static let maximumPeers = 8
    static func validate(peers: Int) throws {
        guard peers <= maximumPeers else { throw ChatTransferError(interfaceKey: "Conversations are limited to 9 people, including you.") }
    }
}

/// Tracks who cannot open an encrypted conversation. The server's member list is the
/// authority, so an unanswered request is settled by reading that list again. Nothing
/// is saved locally and nothing is ever sent again without the user asking.
@MainActor final class ChatMemberAccessRecovery: ObservableObject {
    @Published private var broken: [Int64: Set<Int64>] = [:]
    @Published private var unconfirmed: [Int64: Set<Int64>] = [:]
    private var account: Int?

    func withoutAccess(channelID: Int64, account: Int) -> Set<Int64> { self.account == account ? broken[channelID] ?? [] : [] }
    func isUnconfirmed(_ userID: Int64, channelID: Int64, account: Int) -> Bool {
        self.account == account && unconfirmed[channelID]?.contains(userID) == true
    }

    /// A fresh member list also settles any request whose reply was lost.
    func update(_ membership: MemberList, channelID: Int64, account: Int) {
        activate(account)
        if broken[channelID] ?? [] != membership.withoutAccess { broken[channelID] = membership.withoutAccess }
        if unconfirmed[channelID] != nil { unconfirmed[channelID] = nil }
    }

    func receive(_ event: ChatLiveEvent, account: Int) {
        guard event.name == "client.channel.brokenuser" || event.name == "client.channel.rescue", let channelID = event.channelID,
              let userID = event.payload["user_id"]?.integer ?? event.payload["data"]?["user_id"]?.integer, channelID > 0, userID > 0 else { return }
        activate(account)
        if event.name == "client.channel.rescue" {
            broken[channelID]?.remove(userID); unconfirmed[channelID]?.remove(userID)
        } else { broken[channelID, default: []].insert(userID) }
    }

    /// Sends one request, then reads the member list to confirm it.
    func restore(userID: Int64, channelID: Int64, account: Int, dispatch: () async throws -> Void,
                 read: () async throws -> MemberList, check: () throws -> Void) async throws {
        try check(); try Task.checkCancellation(); activate(account)
        func markUnconfirmed() -> ChatTransferError {
            unconfirmed[channelID, default: []].insert(userID)
            return ChatTransferError(interfaceKey: "Restoring access could not be confirmed. Refresh the member list to check; the request will not be sent again automatically.")
        }
        do { try await dispatch() }
        catch {
            try check()
            guard (error as? ChatAPIError)?.mayHaveAppliedMutation ?? true else { throw error }
            throw markUnconfirmed()
        }
        try check()
        let membership: MemberList
        do { membership = try await read() } catch { try check(); throw markUnconfirmed() }
        try check()
        update(membership, channelID: channelID, account: account)
        if membership.withoutAccess.contains(userID) { throw markUnconfirmed() }
    }

    private func activate(_ value: Int) {
        guard account != value else { return }
        account = value; broken = [:]; unconfirmed = [:]
    }
}
