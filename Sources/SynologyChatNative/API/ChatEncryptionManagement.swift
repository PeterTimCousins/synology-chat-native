import Foundation
import Sodium

/// Offline plans only. No API requests, persistence, account initialization or
/// server mutation occurs here. A caller must freshly verify the account and
/// inventory, serialize changes and confirm canonical readback before publishing.
enum ChatEncryptionManagement {
    enum Failure: LocalizedError, Equatable {
        case passphraseLength, confirmationMismatch, initializationWouldReplaceKeys
        case incompleteInventory, invalidInventory, nothingReadable, unsafeContentKey
        var errorDescription: String? { message() }
        func message(language:NativeInterfaceLanguage = NativeInterfaceLanguageRuntime.current,bundle:Bundle? = nil)->String {
            switch self {
            case .passphraseLength: return NativeLocalizedStrings.text("Use an encryption password between 8 and 64 characters.",language:language,bundle:bundle ?? NativeLocalizedStrings.resourceBundle)
            case .confirmationMismatch: return NativeLocalizedStrings.text("The encryption passwords do not match.",language:language,bundle:bundle ?? NativeLocalizedStrings.resourceBundle)
            case .initializationWouldReplaceKeys: return NativeLocalizedStrings.text("Encryption keys already exist or are incomplete. Initialization cannot replace them.",language:language,bundle:bundle ?? NativeLocalizedStrings.resourceBundle)
            case .incompleteInventory: return NativeLocalizedStrings.text("All encrypted conversations and archives must be checked before renewing keys.",language:language,bundle:bundle ?? NativeLocalizedStrings.resourceBundle)
            case .invalidInventory: return NativeLocalizedStrings.text("The encrypted conversation or archive key list is invalid.",language:language,bundle:bundle ?? NativeLocalizedStrings.resourceBundle)
            case .nothingReadable: return NativeLocalizedStrings.text("None of your encrypted conversations or archives could be opened with this key, so renewal was stopped. Nothing was changed.",language:language,bundle:bundle ?? NativeLocalizedStrings.resourceBundle)
            case .unsafeContentKey: return NativeLocalizedStrings.text("A conversation or archive key opened but is in a form this app cannot renew safely. Nothing was changed.",language:language,bundle:bundle ?? NativeLocalizedStrings.resourceBundle)
            }
        }
    }
    enum Operation { case initialSetup, passwordRewrap, destructiveReset, keyRenewal }
    struct Envelope: Equatable {
        let id: Int64
        /// As the server sent it, so it may be empty or damaged until a plan opens it.
        let wrappedKey: String
    }
    struct Inventory {
        let channels: [Envelope]
        let archives: [Envelope]
        /// Established by the account-scoped, strict official renewal inventory reader,
        /// not inferred from an empty/failed/partially paged response.
        let isComplete: Bool
        /// Only for naming an archive in the review. Never part of a key decision.
        var archiveDetails: [Int64: ChatArchive] = [:]
    }
    struct Plan {
        let operation: Operation
        let original: ChatEncryptionKeyPair
        let replacement: ChatEncryptionKeyPair
        let channels: [Envelope]
        let archives: [Envelope]
        /// Entries the current private key does not open, which a renewal cannot carry over.
        var omittedChannelIDs: [Int64] = []
        var omittedArchiveIDs: [Int64] = []
        // No plaintext private/channel key or password is retained in a plan.
    }

    static func validatePassphrase(_ password: String, confirmation: String) throws {
        guard (8...64).contains(password.utf16.count), (8...64).contains(confirmation.utf16.count) else {
            throw Failure.passphraseLength
        }
        // JavaScript compares literal strings. Swift's canonical Unicode
        // equality must not accept two differently encoded password inputs.
        guard password.utf8.elementsEqual(confirmation.utf8) else { throw Failure.confirmationMismatch }
    }

    static func generateKeyPair(password: String, confirmation: String) throws -> ChatEncryptionKeyPair {
        try validatePassphrase(password, confirmation: confirmation)
        guard let keys = Sodium().box.keyPair() else { throw ChatCryptoError.operationFailed }
        let publicKey = Data(keys.publicKey), privateKey = Data(keys.secretKey)
        try validate(publicKey: publicKey, privateKey: privateKey)
        return ChatEncryptionKeyPair(public_key: publicKey.base64EncodedString(),
            private_key_enc: try ChatContentCrypto.wrapPrivateKey(privateKey, password: password))
    }

    static func validateKeyPair(_ pair: ChatEncryptionKeyPair, password: String) throws {
        _ = try privateKey(pair, password: password)
    }

    static func initialPlan(existing: ChatEncryptionKeyPair, password: String, confirmation: String) throws -> Plan {
        // Public-only records are valid for peers but are not empty own state.
        // Never make initial setup an implicit forgot-password reset.
        guard existing.public_key.isEmpty, existing.private_key_enc.isEmpty else {
            throw Failure.initializationWouldReplaceKeys
        }
        return Plan(operation: .initialSetup, original: existing,
            replacement: try generateKeyPair(password: password, confirmation: confirmation), channels: [], archives: [])
    }

    static func passwordRewrapPlan(existing: ChatEncryptionKeyPair, oldPassword: String,
                                   password: String, confirmation: String) throws -> Plan {
        try validatePassphrase(password, confirmation: confirmation)
        let key = try privateKey(existing, password: oldPassword)
        let replacement = ChatEncryptionKeyPair(public_key: existing.public_key,
            private_key_enc: try ChatContentCrypto.wrapPrivateKey(key, password: password))
        return Plan(operation: .passwordRewrap, original: existing, replacement: replacement, channels: [], archives: [])
    }

    /// Forgotten-password reset deliberately replaces the asymmetric key pair.
    /// Existing content envelopes are NOT rewrapped; this cannot recover history.
    static func resetPlan(existing: ChatEncryptionKeyPair, password: String, confirmation: String) throws -> Plan {
        guard existing.isInitialized,
              (try? ChatContentCrypto.decodeBase64(existing.public_key).count) == 32,
              (try? ChatContentCrypto.decodeBase64(existing.private_key_enc).count) == 84 else { throw ChatCryptoError.invalidKey }
        return Plan(operation: .destructiveReset, original: existing,
                    replacement: try generateKeyPair(password: password, confirmation: confirmation), channels: [], archives: [])
    }

    /// Preserves the symmetric content keys, unlike a destructive reset. An entry the
    /// current key does not open is left out, as the official client does, but the plan
    /// names it: ChatEncryptionRenewalReview then requires the user to accept each omission.
    static func renewalPlan(existing: ChatEncryptionKeyPair, oldPassword: String,
                            password: String, confirmation: String, inventory: Inventory) throws -> Plan {
        try validatePassphrase(password, confirmation: confirmation)
        guard inventory.isComplete else { throw Failure.incompleteInventory }
        for entries in [inventory.channels, inventory.archives] {
            guard entries.count <= 10_000, Set(entries.map(\.id)).count == entries.count,
                  entries.allSatisfy({ $0.id > 0 }) else { throw Failure.invalidInventory }
        }
        // A wrong password stops here, before any entry could look unreadable.
        let oldPrivate = try privateKey(existing, password: oldPassword)
        let oldPublic = try ChatContentCrypto.decodeBase64(existing.public_key)
        func open(_ entries: [Envelope]) throws -> [(Int64, Data)] {
            try entries.compactMap { entry in
                try contentKey(entry.wrappedKey, publicKey: oldPublic, privateKey: oldPrivate).map { (entry.id, $0) }
            }
        }
        // Validate the whole inventory before generating or returning a plan.
        let channels = try open(inventory.channels), archives = try open(inventory.archives)
        // Losing everything at once points to the wrong key, not to damaged entries.
        guard !(channels.isEmpty && archives.isEmpty) || (inventory.channels.isEmpty && inventory.archives.isEmpty) else {
            throw Failure.nothingReadable
        }
        let openedChannels = Set(channels.map(\.0)), openedArchives = Set(archives.map(\.0))
        let replacement = try generateKeyPair(password: password, confirmation: confirmation)
        let newPublic = try ChatContentCrypto.decodeBase64(replacement.public_key)
        func reseal(_ entries: [(Int64, Data)]) throws -> [Envelope] {
            try entries.map { Envelope(id: $0.0, wrappedKey: try ChatContentCrypto.wrapChannelKey($0.1, publicKey: newPublic)) }
        }
        return Plan(operation: .keyRenewal, original: existing, replacement: replacement,
            channels: try reseal(channels), archives: try reseal(archives),
            omittedChannelIDs: inventory.channels.map(\.id).filter { !openedChannels.contains($0) }.sorted(),
            omittedArchiveIDs: inventory.archives.map(\.id).filter { !openedArchives.contains($0) }.sorted())
    }

    /// Returns nil only when the sealed box itself does not open. Every other failure
    /// throws: leaving out a key that does open would lose that history for good.
    private static func contentKey(_ wrapped: String, publicKey: Data, privateKey: Data) throws -> Data? {
        // The official decoder may accept Base64 that Foundation refuses, so try every
        // spelling of the alphabet before calling an entry unreadable.
        var text = wrapped.filter { !$0.isWhitespace && $0 != "=" }
            .replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        text += String(repeating: "=", count: (4 - text.utf8.count % 4) % 4)
        guard (try? ChatContentCrypto.decodeBase64(text)) != nil else { return nil }
        do { return try ChatContentCrypto.unwrapChannelKey(text, publicKey: publicKey, privateKey: privateKey) }
        catch ChatCryptoError.authenticationFailed { return nil }
        catch { throw Failure.unsafeContentKey }
    }

    private static func privateKey(_ pair: ChatEncryptionKeyPair, password: String) throws -> Data {
        guard pair.isInitialized else { throw ChatCryptoError.invalidKey }
        let publicKey = try ChatContentCrypto.decodeBase64(pair.public_key)
        let privateKey = try ChatContentCrypto.unlockPrivateKey(pair.private_key_enc, password: password)
        try validate(publicKey: publicKey, privateKey: privateKey)
        return privateKey
    }
    private static func validate(publicKey: Data, privateKey: Data) throws {
        guard publicKey.count == 32, privateKey.count == 32 else { throw ChatCryptoError.invalidKey }
        let challenge = Data(repeating: 0xA5, count: 32)
        let envelope = try ChatContentCrypto.wrapChannelKey(challenge, publicKey: publicKey)
        guard try ChatContentCrypto.unwrapChannelKey(envelope, publicKey: publicKey, privateKey: privateKey) == challenge else {
            throw ChatCryptoError.authenticationFailed
        }
    }
}
