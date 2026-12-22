import Foundation
import CryptoKit

/// Official renewal uses the full joined Channel/list v5 response and the full
/// Archive/list v1 {type:"encrypted"} response. Neither request is paginated in
/// the current vendor client (Data.MultiBase/Interface and Encrypt.Panel.RenewKey).
enum ChatEncryptionRenewal {
    /// Keys about to be written, or read back after writing, must be well formed. Keys found
    /// before renewal may be missing or damaged, but a change to one still has to show.
    static func fingerprint(channels: [ChatEncryptionManagement.Envelope], archives: [ChatEncryptionManagement.Envelope],
                            allowsDamagedKeys: Bool = false) throws -> String {
        var bytes = Data("ChatEncryptionInventory-v1\0".utf8)
        for (tag, entries) in [(UInt8(1), channels), (UInt8(2), archives)] {
            guard entries.count <= 10_000, Set(entries.map(\.id)).count == entries.count else { throw ChatEncryptionManagement.Failure.invalidInventory }
            bytes.append(tag)
            var count = UInt64(entries.count).bigEndian
            withUnsafeBytes(of: &count) { bytes.append(contentsOf: $0) }
            for entry in entries.sorted(by: { $0.id < $1.id }) {
                guard entry.id > 0, allowsDamagedKeys || (entry.wrappedKey.utf8.count <= 256 && (try? ChatContentCrypto.decodeBase64(entry.wrappedKey).count) == 92) else { throw ChatEncryptionManagement.Failure.invalidInventory }
                var id = entry.id.bigEndian
                withUnsafeBytes(of: &id) { bytes.append(contentsOf: $0) }
                let value = Data(entry.wrappedKey.utf8)
                var count = UInt64(value.count).bigEndian
                withUnsafeBytes(of: &count) { bytes.append(contentsOf: $0) }; bytes.append(value)
            }
        }
        return SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }
    static func fingerprint(_ inventory: ChatEncryptionManagement.Inventory) throws -> String {
        guard inventory.isComplete else { throw ChatEncryptionManagement.Failure.incompleteInventory }
        return try fingerprint(channels: inventory.channels, archives: inventory.archives, allowsDamagedKeys: true)
    }

    struct ChannelList: Decodable {
        let channels: [ChatChannel]
        let envelopes: [ChatEncryptionManagement.Envelope]
        private enum Keys: String, CodingKey { case channels }
        init(from decoder: Decoder) throws {
            let box = try decoder.container(keyedBy: Keys.self)
            let strict = try box.decode([Channel].self, forKey: .channels)
            try validateScope(decoder, count: strict.count)
            guard Set(strict.map(\.id)).count == strict.count, strict.allSatisfy({ $0.id > 0 }) else { throw ChatAPIError.invalidResponse }
            channels = try box.decode([ChatChannel].self, forKey: .channels)
            envelopes = strict.filter(\.encrypted).map { .init(id: $0.id, wrappedKey: $0.wrapped ?? "") }.sorted { $0.id < $1.id }
        }
    }
    struct ArchiveList: Decodable {
        let envelopes: [ChatEncryptionManagement.Envelope]
        /// Names and periods for the review. A row this app cannot show is still renewed.
        let details: [Int64: ChatArchive]
        private struct Detail: Decodable {
            let archive: ChatArchive?
            init(from decoder: Decoder) throws { archive = try? ChatArchive(from: decoder) }
        }
        private struct Archive: Decodable {
            struct Properties: Decodable { let channel: Channel }
            let archive_id: Int64
            let props: Properties
        }
        private enum Keys: String, CodingKey { case archives }
        init(from decoder: Decoder) throws {
            let rows = try decoder.container(keyedBy: Keys.self).decode([Archive].self, forKey: .archives)
            try validateScope(decoder, count: rows.count)
            guard Set(rows.map(\.archive_id)).count == rows.count, rows.allSatisfy({ $0.archive_id > 0 && $0.props.channel.id > 0 && $0.props.channel.encrypted }) else { throw ChatAPIError.invalidResponse }
            envelopes = rows.map { .init(id: $0.archive_id, wrappedKey: $0.props.channel.wrapped ?? "") }.sorted { $0.id < $1.id }
            details = Dictionary(uniqueKeysWithValues: try decoder.container(keyedBy: Keys.self).decode([Detail].self, forKey: .archives)
                .compactMap(\.archive).map { ($0.id, $0) })
        }
    }
    private struct Channel: Decodable {
        let id: Int64
        let encrypted: Bool
        let wrapped: String?
        private enum Keys: String, CodingKey { case id = "channel_id", encrypted, wrapped = "channel_key_enc" }
        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: Keys.self)
            id = try fields.decode(Int64.self, forKey: .id)
            encrypted = try fields.decode(Bool.self, forKey: .encrypted)
            wrapped = try fields.decodeIfPresent(String.self, forKey: .wrapped)
        }
    }
    private struct Key: CodingKey {
        let stringValue: String
        var intValue: Int? { nil }
        init?(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { return nil }
    }
    private static func validateScope(_ decoder: Decoder, count: Int) throws {
        guard count <= 10_000 else { throw ChatAPIError.invalidResponse }
        let box = try decoder.container(keyedBy: Key.self)
        for name in ["has_more", "more", "hasMore"] {
            let key = Key(stringValue: name)!
            if box.contains(key), !(try box.decodeNil(forKey: key)) {
                guard try box.decode(Bool.self, forKey: key) == false else { throw ChatEncryptionManagement.Failure.incompleteInventory }
            }
        }
        for name in ["next", "next_offset", "next_cursor", "cursor", "offset", "limit", "page", "page_size"] {
            let key = Key(stringValue: name)!
            // Unexpected paging contracts cannot silently become complete.
            if box.contains(key), !(try box.decodeNil(forKey: key)) { throw ChatEncryptionManagement.Failure.incompleteInventory }
        }
        for name in ["total", "total_count"] {
            let key = Key(stringValue: name)!
            if box.contains(key) { guard try box.decode(Int.self, forKey: key) == count else { throw ChatEncryptionManagement.Failure.incompleteInventory } }
        }
    }
}

struct ChatEncryptionRenewalReview {
    /// One conversation or archive period the current key does not open.
    struct Omission: Hashable {
        enum Kind { case conversation, archive }
        let kind: Kind
        let id: Int64
        let name: String
    }
    let snapshot: ChatEncryptionManagementSnapshot
    let accountLabel: String
    let channelCount: Int
    let archiveCount: Int
    let plan: ChatEncryptionManagement.Plan
    let keyGeneration: Int
    private(set) var hasKeyBackup = false
    let omissions: [Omission]
    private(set) var acceptsOmissions: Bool
    var isReadyToRenew: Bool { hasKeyBackup && acceptsOmissions }
    private let context: ChatEncryptionManagementReviewScope
    private let originalInventoryFingerprint: String

    init(snapshot: ChatEncryptionManagementSnapshot, inventory: ChatEncryptionManagement.Inventory,
         plan: ChatEncryptionManagement.Plan, accountLabel: String, keyGeneration: Int = 0,
         omissions: [Omission] = []) throws {
        context = try .init(snapshot: snapshot, accountLabel: accountLabel)
        guard plan.operation == .keyRenewal,
              ChatEncryptionWriteRecord.pairFingerprint(plan.original) == ChatEncryptionWriteRecord.pairFingerprint(snapshot.owner.pair),
              plan.replacement.public_key != plan.original.public_key,
              (try? ChatContentCrypto.decodeBase64(plan.replacement.public_key).count) == 32,
              (try? ChatContentCrypto.decodeBase64(plan.replacement.private_key_enc).count) == 84,
              (plan.channels.map(\.id) + plan.omittedChannelIDs).sorted() == inventory.channels.map(\.id).sorted(),
              (plan.archives.map(\.id) + plan.omittedArchiveIDs).sorted() == inventory.archives.map(\.id).sorted(),
              // Nothing may be left out without being shown to the user.
              omissions.filter({ $0.kind == .conversation }).map(\.id).sorted() == plan.omittedChannelIDs,
              omissions.filter({ $0.kind == .archive }).map(\.id).sorted() == plan.omittedArchiveIDs else { throw ChatAPIError.invalidResponse }
        originalInventoryFingerprint = try ChatEncryptionRenewal.fingerprint(inventory)
        _ = try ChatEncryptionRenewal.fingerprint(channels: plan.channels, archives: plan.archives)
        self.snapshot = snapshot; self.accountLabel = accountLabel; self.plan = plan; self.keyGeneration = keyGeneration
        channelCount = plan.channels.count; archiveCount = plan.archives.count
        self.omissions = omissions; acceptsOmissions = omissions.isEmpty
    }
    func afterSavingOldKeyBackup() -> Self {
        var copy = self; copy.hasKeyBackup = true; return copy
    }
    func acceptingOmissions(_ accepted: Bool) -> Self {
        var copy = self; copy.acceptsOmissions = accepted || omissions.isEmpty; return copy
    }
    func matches(_ snapshot: ChatEncryptionManagementSnapshot, inventory: ChatEncryptionManagement.Inventory) -> Bool {
        context.matches(snapshot) && (try? ChatEncryptionRenewal.fingerprint(inventory)) == originalInventoryFingerprint
    }
}

extension ChatAPIClient {
    func encryptionRenewalInventory() async throws -> (ChatEncryptionManagement.Inventory, [ChatChannel]) {
        let channelRequest = try requestForCall(api: "SYNO.Chat.Channel", method: "list", version: 5, parameters: ["is_joined": .bool(true)])
        let channels: ChatEncryptionRenewal.ChannelList = try await perform(channelRequest)
        try Task.checkCancellation()
        let archiveRequest = try requestForCall(api: "SYNO.Chat.Archive", method: "list", version: 1, parameters: ["type": .string("encrypted")])
        let archives: ChatEncryptionRenewal.ArchiveList = try await perform(archiveRequest)
        let inventory = ChatEncryptionManagement.Inventory(channels: channels.envelopes, archives: archives.envelopes, isComplete: true, archiveDetails: archives.details)
        _ = try ChatEncryptionRenewal.fingerprint(inventory)
        return (inventory, channels.channels)
    }
    func applyEncryptionRenewalPlan(_ plan: ChatEncryptionManagement.Plan, connectionID: String?) async throws {
        guard plan.operation == .keyRenewal, plan.original.isInitialized,
              (try? ChatContentCrypto.decodeBase64(plan.original.public_key).count) == 32,
              (try? ChatContentCrypto.decodeBase64(plan.original.private_key_enc).count) == 84,
              plan.original.public_key != plan.replacement.public_key,
              (try? ChatContentCrypto.decodeBase64(plan.replacement.public_key).count) == 32,
              (try? ChatContentCrypto.decodeBase64(plan.replacement.private_key_enc).count) == 84,
              let connectionID, !connectionID.isEmpty, connectionID.utf8.count <= 512 else { throw ChatAPIError.invalidResponse }
        _ = try ChatEncryptionRenewal.fingerprint(channels: plan.channels, archives: plan.archives)
        try await callVoid(api: "SYNO.Chat.User", method: "update_key", version: 2, parameters: [
            "conn_id": .string(connectionID), "public_key": .string(plan.replacement.public_key), "private_key_enc": .string(plan.replacement.private_key_enc),
            "channel_ids": .array(plan.channels.map { .integer($0.id) }), "channel_key_encs": .array(plan.channels.map { .string($0.wrappedKey) }),
            "archive_ids": .array(plan.archives.map { .integer($0.id) }), "archive_key_encs": .array(plan.archives.map { .string($0.wrappedKey) })])
    }
}
