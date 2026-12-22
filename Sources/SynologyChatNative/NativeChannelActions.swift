import Foundation

/// The channel exists and earlier messages are archived, but adding people did not finish.
struct ChatHistoryArchivedError: LocalizedError {
    let reason: String
    var errorDescription: String? { NativeLocalizedStrings.object("Earlier messages were archived, but the invitation did not finish. %@", reason) }
}

/// A conversion or creation that finished, with the reason if adding more people did not.
struct ChatChannelConversionOutcome {
    let channel: ChatChannel
    var addFailure: String?
}

// MARK: - Administrator policy and shared gates

@MainActor extension NativeChatPreviewModel {
    /// Pins and files also work in an encrypted conversation once it is unlocked. Hashtags and
    /// links stay out because the server reads message text to build them.
    func canBrowsePinsAndFiles(_ channelID: Int64) -> Bool {
        connected && canRead(channelID) && channels.first { $0.id == channelID }.map { $0.is_joined != false } == true
    }
    func isEncryptedConversation(_ channelID: Int64?) -> Bool { channels.first { $0.id == channelID }?.encrypted == true }

    /// Setting up keys is pointless when the administrator does not allow encryption.
    /// An unknown policy or permission never hides it.
    var offersEncryptionSetup: Bool {
        !serverPolicy.encryptionDisabled && channelPermissions.map { $0.allows("channel_encryption") } != false
    }
    /// An account that already has keys, or an unfinished key change, can still reach the settings.
    var showsEncryptionSettings: Bool {
        offersEncryptionSetup || hasEncryptionKeyPair || encryptionChanges.pending != nil || encryptionChanges.recoveryError != nil
    }

    func membersWithoutAccess(_ channelID: Int64) -> Set<Int64> { memberAccess.withoutAccess(channelID: channelID, account: accountGeneration) }
    func accessRecoveryUnconfirmed(_ userID: Int64, channelID: Int64) -> Bool {
        memberAccess.isUnconfirmed(userID, channelID: channelID, account: accountGeneration)
    }
}

// MARK: - Adding people as a separate, recorded step

@MainActor extension NativeChatPreviewModel {
    func canAddDuringCreation(encrypted: Bool, to user: ChatUser) -> Bool {
        user.user_id != userID && user.canStartConversation && (!encrypted || ChatEncryptedChannelInvitation.hasUsablePublicKey(user))
    }
    /// The server is known to refuse invitations from this account.
    var cannotAddPeople: Bool { channelPermissions.map { !$0.allows("channel_invite") } == true }
    func addingFailure(_ error: Error) -> String {
        error is CancellationError ? NativeLocalizedStrings.text("Adding people stopped because the connection, conversation or encryption changed.") : error.localizedDescription
    }
    /// Invites people the user already reviewed to a channel that was just made or converted.
    func addPeople(_ people: [ChatUser], to channel: ChatChannel) async throws {
        guard !people.isEmpty else { return }
        let snapshot = try await invitationSnapshot(channelID: channel.id)
        guard snapshot.channel.sameInvitationScope(as: channel), snapshot.channel.name == channel.name else {
            throw ChatTransferError(interfaceKey: "This channel changed. Close this window and reopen Add people to review it.")
        }
        for person in people {
            guard let current = snapshot.users.first(where: { $0.user_id == person.user_id }), current.canStartConversation,
                  current.username == person.username, current.nickname == person.nickname else {
                throw ChatTransferError(interfaceKey: "A selected person changed or is no longer available. Refresh and review the selection.")
            }
        }
        let missing = Set(people.map(\.user_id)).subtracting(snapshot.members)
        guard !missing.isEmpty else { return }
        try await inviteMembers(missing, channelID: channel.id, reviewed: snapshot)
    }
}

// MARK: - Hiding earlier messages from new members

@MainActor extension NativeChatPreviewModel {
    /// Offered only when there is history to hide and the server lets this account archive it.
    func offersHistoryHiding(_ channel: ChatChannel) -> Bool {
        channel.supportsHistoryArchiving && channelPermissions?.allows("channel_archive") == true
            && pendingHistoryArchives[channel.id] == nil && channelActionRecoveryError == nil
            && (selection != channel.id || loadingHistory || !posts.isEmpty)
    }
    /// Moves everything sent so far to the archive. Throws unless the archive was confirmed.
    private func archiveCurrentHistory(channelID: Int64) async throws {
        do {
            let review = try await prepareHistoryArchive(channelID: channelID)
            try Task.checkCancellation()
            try await archiveHistory(review)
        } catch is CancellationError { throw CancellationError() }
        catch { throw ChatTransferError(message: NativeLocalizedStrings.object("%@ No one was added.", error.localizedDescription)) }
    }
    func archiveThenInvite(_ ids: Set<Int64>, channelID: Int64, reviewed: ChatChannelInvitationSnapshot) async throws {
        // Check the invitation first, so history is not archived for an invitation that cannot be sent.
        let fresh = try await invitationSnapshot(channelID: channelID)
        guard fresh.accountGeneration == reviewed.accountGeneration, fresh.channel.sameInvitationScope(as: reviewed.channel),
              pendingInvitations[channelID] == nil, !ids.isEmpty, ids.isDisjoint(with: fresh.members) else {
            throw ChatTransferError(interfaceKey: "The channel or member list changed. Refresh and review the people again.")
        }
        guard !fresh.channel.encrypted || fresh.keyGeneration == reviewed.keyGeneration && fresh.ownerKeys == reviewed.ownerKeys else {
            throw ChatTransferError(interfaceKey: "An invitation recipient or encryption key changed. Refresh and review the people before inviting them.")
        }
        for id in ids {
            guard let old = reviewed.users.first(where: { $0.user_id == id }), let new = fresh.users.first(where: { $0.user_id == id }),
                  new.canStartConversation, old.username == new.username, old.nickname == new.nickname,
                  !fresh.channel.encrypted || ChatEncryptedChannelInvitation.hasUsablePublicKey(new) else {
                throw ChatTransferError(interfaceKey: "A selected person changed or is no longer available. Refresh and review the selection.")
            }
            // The invitation is sealed for the reviewed key.
            guard !fresh.channel.encrypted || (try? ChatEncryptedChannelInvitation.publicKey(old)) == (try? ChatEncryptedChannelInvitation.publicKey(new)) else {
                throw ChatTransferError(interfaceKey: "An invitation recipient or encryption key changed. Refresh and review the people before inviting them.")
            }
        }
        try await archiveCurrentHistory(channelID: channelID)
        do { try await inviteMembers(ids, channelID: channelID, reviewed: reviewed) }
        catch { throw ChatHistoryArchivedError(reason: addingFailure(error)) }
    }
    func archiveThenInviteGuest(_ change: ChatGuestChange, original: ChatChannelGuestsSnapshot) async throws -> ChatChannelGuestsSnapshot {
        let id = original.channel.id
        guard case .invite = change, !guestManagement.busy, guestManagement.recoveryError == nil, guestManagement.pending[id] == nil else {
            throw ChatTransferError(interfaceKey: "Check the pending guest action before making another change.")
        }
        let fresh = try await loadChannelGuests(channelID: id)
        guard fresh.accountGeneration == original.accountGeneration else { throw CancellationError() }
        _ = try ChatGuestActionRecord(change: change, snapshot: fresh)
        try await archiveCurrentHistory(channelID: id)
        do { return try await changeChannelGuest(change, original: fresh) }
        catch { throw ChatHistoryArchivedError(reason: addingFailure(error)) }
    }
}

// MARK: - Turning a conversation into a channel

@MainActor extension NativeChatPreviewModel {
    /// People who cannot be in the new channel: deactivated accounts, and people without
    /// encryption keys when the new channel is encrypted.
    func peopleLeftOut(of snapshot: ChatChannelPromotionSnapshot, mode: ChatChannelPromotionMode) -> Set<Int64> {
        guard mode == .newChannel else { return [] }
        guard snapshot.channel.encrypted else { return snapshot.unavailableIDs }
        let ready = Set(snapshot.users.filter(ChatEncryptedChannelInvitation.hasUsablePublicKey).map(\.user_id))
        return snapshot.memberIDs.subtracting(ready).subtracting([userID].compactMap { $0 })
    }
    /// Everyone besides this account who would be invited to a new channel.
    func peopleToInvite(from snapshot: ChatChannelPromotionSnapshot, draft: ChatChannelPromotionDraft) -> Set<Int64> {
        guard draft.mode == .newChannel else { return [] }
        return draft.targetMembers(from: snapshot).subtracting(peopleLeftOut(of: snapshot, mode: .newChannel)).subtracting([userID].compactMap { $0 })
    }
    func convertConversation(_ snapshot: ChatChannelPromotionSnapshot, draft: ChatChannelPromotionDraft) async throws -> ChatChannelConversionOutcome {
        let channel: ChatChannel, people: Set<Int64>
        switch (draft.mode, snapshot.channel.encrypted) {
        case (.newChannel, false):
            // The people are part of the recorded creation, so there is no second step.
            return .init(channel: try await promoteConversation(snapshot, draft: draft))
        case (.convert, _):
            channel = try await promoteConversation(snapshot, draft: draft)
            people = draft.addedMemberIDs
        case (.newChannel, true):
            let fresh = try await loadPromotionSnapshot(channelID: snapshot.channel.id)
            guard fresh.accountGeneration == snapshot.accountGeneration, fresh.memberIDs == snapshot.memberIDs, fresh.unavailableIDs == snapshot.unavailableIDs,
                  snapshot.confirmsPeople(draft.addedMemberIDs, in: fresh.users),
                  peopleLeftOut(of: fresh, mode: .newChannel) == peopleLeftOut(of: snapshot, mode: .newChannel) else {
                throw ChatTransferError(interfaceKey: "Members or permissions changed. Reopen this form before continuing.")
            }
            people = peopleToInvite(from: snapshot, draft: draft)
            guard people.isEmpty || channelPermissions?.allows("channel_invite") == true else {
                throw ChatTransferError(interfaceKey: "Your account cannot add people to channels, so a new channel with these people cannot be created.")
            }
            guard canCreateEncryptedChannel else { throw ChatTransferError(interfaceKey: "Unlock encryption before creating an encrypted channel.") }
            // Opening the new channel would close the form before the people are added.
            channel = try await createChannel(name: draft.normalized.name, purpose: draft.normalized.purpose, kind: .private, encrypted: true, opening: false)
        }
        do {
            try await addPeople(snapshot.users.filter { people.contains($0.user_id) }, to: channel)
            return .init(channel: channel)
        } catch { return .init(channel: channel, addFailure: addingFailure(error)) }
    }
}

extension ChatWebhookSnapshot {
    /// Adds a channel the user just made to the choices, without another read that would replace their edits.
    func adding(_ channel: ChatChannel) -> Self {
        let channels = catalogue.channels.filter { $0.id != channel.id } + [channel]
        return .init(detail: detail, kind: kind, catalogue: .init(entries: catalogue.entries, channels: channels, ownerID: catalogue.ownerID,
                     canCreate: catalogue.canCreate, commands: catalogue.commands, accountGeneration: catalogue.accountGeneration, knownChannels: catalogue.knownChannels))
    }
}
