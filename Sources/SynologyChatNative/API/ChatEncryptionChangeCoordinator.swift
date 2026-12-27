import Foundation
import Combine
import CryptoKit

struct ChatEncryptionManagementSnapshot {
    let owner: ChatEncryptionOwnerState
    let accountGeneration: Int
    let connectionID: String?
    let accountScope: String?
    init(owner: ChatEncryptionOwnerState, accountGeneration: Int, connectionID: String?, accountScope: String? = nil) {
        self.owner = owner; self.accountGeneration = accountGeneration; self.connectionID = connectionID; self.accountScope = accountScope
    }
}
enum ChatEncryptionChange {
    case setup(password: String, confirmation: String)
    case rewrap(oldPassword: String, password: String, confirmation: String)
    case rewrapUnlocked(password:String,confirmation:String)
    case reset(password: String, confirmation: String, review: ChatEncryptionResetReview)
    case renew(review: ChatEncryptionRenewalReview)
    var requiresConnection: Bool {
        switch self { case .setup:return false;case .rewrap,.rewrapUnlocked,.reset,.renew:return true }
    }
    var method: String {
        switch self { case .setup: return "set"; case .rewrap, .rewrapUnlocked: return "change_password"; case .reset, .renew: return "update_key" }
    }
    var version: Int { if case .setup = self { return 3 }; return 2 }
}

/// A private uncertainty receipt contains only intent and fingerprints, never a
/// password, raw private key or server-wrapped private key. Loading cannot write.
struct ChatEncryptionWriteRecord: ChatAccountActionRecord {
    enum Kind: String, Codable { case setup, rewrap, reset, renewal }
    static let journalFolder = "EncryptionChanges"
    let ownerID: Int64
    let kind: Kind
    let originalFingerprint: String
    let desiredFingerprint: String
    let operationID: UUID
    let inventoryFingerprint: String?
    /// Entries left out of a renewal. The server keeps their old keys, so the check after
    /// writing has to ignore them, also after a restart. Absent when nothing was left out.
    let omittedChannelIDs: [Int64]?
    let omittedArchiveIDs: [Int64]?
    var id: Int64 { ownerID }

    init(ownerID: Int64, plan: ChatEncryptionManagement.Plan) throws {
        self.ownerID = ownerID
        switch plan.operation {
        case .initialSetup: kind = .setup
        case .passwordRewrap: kind = .rewrap
        case .destructiveReset: kind = .reset
        case .keyRenewal: kind = .renewal
        }
        originalFingerprint = Self.pairFingerprint(plan.original)
        desiredFingerprint = Self.pairFingerprint(plan.replacement)
        operationID = UUID()
        inventoryFingerprint = plan.operation == .keyRenewal ? try ChatEncryptionRenewal.fingerprint(channels: plan.channels, archives: plan.archives) : nil
        omittedChannelIDs = plan.omittedChannelIDs.isEmpty ? nil : plan.omittedChannelIDs
        omittedArchiveIDs = plan.omittedArchiveIDs.isEmpty ? nil : plan.omittedArchiveIDs
        try validate()
    }
    static func pairFingerprint(_ pair: ChatEncryptionKeyPair) -> String {
        var bytes = Data("SynologyChatEncryptionPair\0".utf8)
        for value in [pair.public_key, pair.private_key_enc] {
            let data = Data(value.utf8)
            var count = UInt64(data.count).bigEndian
            withUnsafeBytes(of: &count) { bytes.append(contentsOf: $0) }
            bytes.append(data)
        }
        return SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }
    func validate() throws {
        guard ownerID > 0, Self.validFingerprint(originalFingerprint), Self.validFingerprint(desiredFingerprint),
              originalFingerprint != desiredFingerprint else { throw ChatAPIError.invalidResponse }
        if kind == .renewal {
            guard let inventoryFingerprint, Self.validFingerprint(inventoryFingerprint) else { throw ChatAPIError.invalidResponse }
            for ids in [omittedChannelIDs ?? [], omittedArchiveIDs ?? []] {
                guard ids.allSatisfy({ $0 > 0 }), Set(ids).count == ids.count else { throw ChatAPIError.invalidResponse }
            }
        } else if inventoryFingerprint != nil || omittedChannelIDs != nil || omittedArchiveIDs != nil { throw ChatAPIError.invalidResponse }
    }
    private static func validFingerprint(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
    func confirmed(in snapshot: ChatEncryptionManagementSnapshot) -> Bool {
        snapshot.owner.userID == ownerID && Self.pairFingerprint(snapshot.owner.pair) == desiredFingerprint
    }
    func confirmsInventory(_ inventory: ChatEncryptionManagement.Inventory?) -> Bool {
        guard kind == .renewal else { return true }
        guard let inventory, inventory.isComplete, let inventoryFingerprint else { return false }
        let channels = Set(omittedChannelIDs ?? []), archives = Set(omittedArchiveIDs ?? [])
        // Every key that was moved must read back exactly as written. A moved entry that
        // is now missing or damaged changes this fingerprint and keeps the receipt.
        return (try? ChatEncryptionRenewal.fingerprint(channels: inventory.channels.filter { !channels.contains($0.id) },
                                                       archives: inventory.archives.filter { !archives.contains($0.id) })) == inventoryFingerprint
    }
}
typealias ChatEncryptionWriteJournal = ChatAccountActionJournal<ChatEncryptionWriteRecord>

@MainActor final class ChatEncryptionChangeCoordinator: ObservableObject {
    @Published private(set) var busy = false
    @Published private(set) var pending: ChatEncryptionWriteRecord?
    @Published private(set) var recoveryError: String?
    private let journal: ChatEncryptionWriteJournal
    private var scope: String?
    private var ownerID: Int64?
    private var revision = UUID()

    init(journal: ChatEncryptionWriteJournal? = nil) { self.journal = journal ?? .init() }
    func activate(scope: String?, ownerID: Int64?) {
        revision = UUID(); busy = false; pending = nil
        self.scope = scope; self.ownerID = ownerID
        guard let scope, ChatNotificationAccountScope.isValid(scope), let ownerID, ownerID > 0 else {
            journal.deactivate()
            recoveryError = NativeLocalizedStrings.text("Encryption changes are disabled until this account can be identified for saved-action recovery.")
            return
        }
        do {
            let records = try journal.activate(scope: scope)
            guard records.count <= 1, records.allSatisfy({ $0.ownerID == ownerID }) else { throw ChatAPIError.invalidResponse }
            pending = records.first; recoveryError = nil
        } catch {
            recoveryError = NativeLocalizedStrings.text("Saved encryption changes could not be read. Changes are disabled; saved records have been preserved.")
        }
    }
    func deactivate() {
        revision = UUID(); busy = false; pending = nil; recoveryError = nil
        scope = nil; ownerID = nil; journal.deactivate()
    }
    func retryRecovery() {
        guard !busy, let scope, let ownerID else { return }
        activate(scope: scope, ownerID: ownerID)
    }
    /// The caller must supply a fresh account/generation-guarded strict read.
    /// Original state, read failures and unknown outcomes cannot dismiss intent. Only the person can, with `acknowledge`.
    func reconcile(_ snapshot: ChatEncryptionManagementSnapshot, inventory: ChatEncryptionManagement.Inventory? = nil) throws {
        guard !busy, recoveryError == nil, snapshot.owner.userID == ownerID,
              let pending, (pending.kind != .reset && pending.kind != .renewal) || snapshot.accountScope == scope,
              pending.confirmed(in: snapshot), pending.confirmsInventory(inventory) else { return }
        try journal.remove(pending); self.pending = nil
    }
    /// Clears only the saved warning, after the person checked the outcome. Nothing is sent.
    func acknowledge(_ record: ChatEncryptionWriteRecord) throws {
        guard !busy, recoveryError == nil, pending == record else { throw ChatAPIError.connection }
        try journal.remove(record); pending = nil
    }
    func perform(_ change: ChatEncryptionChange, original: ChatEncryptionManagementSnapshot,
                 read: () async throws -> ChatEncryptionManagementSnapshot,
                 dispatch: (ChatEncryptionManagement.Plan, String?) async throws -> Void,
                 makeUnlockedRewrap: ((ChatEncryptionKeyPair,String,String) throws -> ChatEncryptionManagement.Plan)? = nil,
                 readRenewalInventory: ((ChatEncryptionManagementSnapshot) async throws -> ChatEncryptionManagement.Inventory)? = nil,
                 check: () throws -> Void) async throws -> ChatEncryptionManagementSnapshot {
        guard scope != nil, let ownerID, ownerID == original.owner.userID,
              !busy, recoveryError == nil, pending == nil else {
            throw ChatTransferError(interfaceKey: "Refresh to check the pending encryption change before making another change.")
        }
        let token = revision, receiptScope = journal.accountScope
        busy = true
        defer { if revision == token { busy = false } }
        var record: ChatEncryptionWriteRecord?
        var dispatched = false
        func current() throws {
            try check(); try Task.checkCancellation()
            guard token == revision, self.ownerID == ownerID, scope == receiptScope else { throw CancellationError() }
        }
        do {
            try current()
            let fresh = try await read()
            try current()
            guard fresh.owner.userID == ownerID, fresh.accountGeneration == original.accountGeneration else { throw CancellationError() }
            guard fresh.owner == original.owner else {
                throw ChatTransferError(interfaceKey: "Encryption keys changed in another client. Refresh before continuing.")
            }
            let connectionID: String?
            if change.requiresConnection {
                guard let value = fresh.connectionID, !value.isEmpty, value == original.connectionID else {
                    throw ChatTransferError(interfaceKey: "The live connection changed. Refresh before changing the encryption password.")
                }
                connectionID = value
            } else { connectionID = nil }
            let plan: ChatEncryptionManagement.Plan
            switch change {
            case .setup(let password, let confirmation):
                plan = try ChatEncryptionManagement.initialPlan(existing: fresh.owner.pair, password: password, confirmation: confirmation)
            case .rewrap(let oldPassword, let password, let confirmation):
                plan = try ChatEncryptionManagement.passwordRewrapPlan(existing: fresh.owner.pair,
                    oldPassword: oldPassword, password: password, confirmation: confirmation)
            case .rewrapUnlocked(let password,let confirmation):
                guard let makeUnlockedRewrap else { throw ChatCryptoError.invalidKey }
                let value = try makeUnlockedRewrap(fresh.owner.pair,password,confirmation)
                guard value.operation == .passwordRewrap,
                      ChatEncryptionWriteRecord.pairFingerprint(value.original) == ChatEncryptionWriteRecord.pairFingerprint(fresh.owner.pair),
                      value.replacement.public_key == fresh.owner.pair.public_key,value.channels.isEmpty,value.archives.isEmpty else { throw ChatCryptoError.invalidKey }
                plan = value
            case .reset(let password, let confirmation, let review):
                guard fresh.accountScope == scope, review.matches(fresh) else { throw CancellationError() }
                plan = try ChatEncryptionManagement.resetPlan(existing: fresh.owner.pair, password: password, confirmation: confirmation)
            case .renew(let review):
                guard review.isReadyToRenew, fresh.accountScope == scope, let readRenewalInventory else { throw CancellationError() }
                let inventory = try await readRenewalInventory(fresh)
                try current()
                guard review.matches(fresh, inventory: inventory) else { throw ChatTransferError(interfaceKey: "Encrypted conversations or archives changed. Review key renewal again.") }
                plan = review.plan
            }
            let intent = try ChatEncryptionWriteRecord(ownerID: ownerID, plan: plan)
            record = intent
            try journal.remember(intent)
            pending = intent
            try current()
            try await NativeChatPreviewModel.dispatching(&dispatched) { try await dispatch(plan, connectionID) }
            try current()
            let after = try await read()
            try current()
            guard after.accountGeneration == original.accountGeneration, after.owner.userID == ownerID else { throw CancellationError() }
            if intent.kind == .reset || intent.kind == .renewal, after.accountScope != scope { throw CancellationError() }
            guard intent.confirmed(in: after) else {
                throw ChatTransferError(interfaceKey: "The encryption change could not be confirmed.")
            }
            if intent.kind == .renewal {
                guard let readRenewalInventory else { throw ChatAPIError.invalidResponse }
                let inventory = try await readRenewalInventory(after)
                try current()
                guard intent.confirmsInventory(inventory) else { throw ChatAPIError.invalidResponse }
            }
            try journal.remove(intent)
            pending = nil
            return after
        } catch {
            if let record, !dispatched {
                do {
                    try journal.removeUndispatched(record, originalScope: receiptScope)
                    if revision == token { pending = nil }
                } catch {
                    if revision == token {
                        recoveryError = NativeLocalizedStrings.text("The undispatched encryption record could not be cleared. Refresh saved-action recovery before continuing.")
                    }
                }
            }
            guard revision == token else { throw CancellationError() }
            if dispatched { ChatLog.unconfirmed(error) }
            if dispatched {
                throw ChatTransferError(interfaceKey: "The encryption change may have reached Synology Chat. Its pending result was saved. Refresh to check the keys; it will not be retried automatically.")
            }
            throw error
        }
    }
}
