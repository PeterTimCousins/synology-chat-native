import Foundation

/// The account/key state displayed in a key-management review. It carries
/// fingerprints, never passwords or private keys. A later state cannot borrow it.
struct ChatEncryptionManagementReviewScope {
    let accountLabel: String
    private let ownerID: Int64
    private let accountGeneration: Int
    private let pairFingerprint: String
    private let connectionID: String
    private let accountScope: String

    init(snapshot: ChatEncryptionManagementSnapshot, accountLabel: String) throws {
        guard snapshot.owner.userID > 0, snapshot.owner.isInitialized, !accountLabel.isEmpty,
              let scope = snapshot.accountScope, ChatNotificationAccountScope.isValid(scope),
              let connection = snapshot.connectionID, !connection.isEmpty, connection.utf8.count <= 512,
              (try? ChatContentCrypto.decodeBase64(snapshot.owner.pair.public_key).count) == 32,
              (try? ChatContentCrypto.decodeBase64(snapshot.owner.pair.private_key_enc).count) == 84 else { throw ChatAPIError.invalidResponse }
        self.accountLabel = accountLabel
        ownerID = snapshot.owner.userID; accountGeneration = snapshot.accountGeneration
        pairFingerprint = ChatEncryptionWriteRecord.pairFingerprint(snapshot.owner.pair)
        connectionID = connection
        accountScope = scope
    }

    func matches(_ snapshot: ChatEncryptionManagementSnapshot) -> Bool {
        accountScope == snapshot.accountScope && ownerID == snapshot.owner.userID && accountGeneration == snapshot.accountGeneration
            && connectionID == snapshot.connectionID
            && pairFingerprint == ChatEncryptionWriteRecord.pairFingerprint(snapshot.owner.pair)
    }
}
typealias ChatEncryptionResetReview = ChatEncryptionManagementReviewScope
