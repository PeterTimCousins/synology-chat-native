import Foundation
import Security

/// Reads and writes this app's own Keychain entries without ever making macOS ask a question.
///
/// macOS ties an entry to the build that made it. A signed app stays the same app after an update. An unsigned
/// one becomes a different app with each build: it cannot read or delete the older entry, and writing to it
/// leaves an entry that nobody can read. Such an entry is left alone, and this build keeps its own beside it.
struct ChatKeychainEntries {
    /// What the Keychain itself does. Tests replace it.
    struct Access {
        var read: (_ service: String, _ name: String) -> (status: OSStatus, data: Data?)
        var write: (_ service: String, _ name: String, _ data: Data) -> OSStatus
        var delete: (_ service: String, _ name: String) -> OSStatus
        var names: (_ service: String) -> (status: OSStatus, names: [String])
    }
    let service: String
    var build = ChatKeychainEntries.currentBuild
    var access = Access.system

    private func own(_ name: String) -> String { name + "#" + build }
    private static func belongsToAnotherBuild(_ status: OSStatus) -> Bool {
        [errSecAuthFailed, errSecInteractionNotAllowed, errSecInvalidOwnerEdit].contains(status)
    }

    /// Nothing is returned for an entry of another build, as if it did not exist.
    func load(_ name: String) throws -> Data? {
        for entry in [own(name), name] {
            let (status, data) = access.read(service, entry)
            if status == errSecSuccess, let data { return data }
            guard status == errSecItemNotFound || Self.belongsToAnotherBuild(status) else { throw ChatSignInError.storage }
        }
        return nil
    }

    func save(_ data: Data, as name: String) throws {
        let found = access.read(service, name).status
        if found == errSecSuccess || found == errSecItemNotFound, writes(data, as: name) {
            _ = access.delete(service, own(name))
            return
        }
        guard writes(data, as: own(name)) else { throw ChatSignInError.storage }
    }

    /// An entry only counts as saved when it can be read again.
    private func writes(_ data: Data, as entry: String) -> Bool {
        guard access.write(service, entry, data) == errSecSuccess else { return false }
        let result = access.read(service, entry)
        return result.status == errSecSuccess && result.data == data
    }

    func remove(_ name: String) throws {
        for entry in [own(name), name] { try delete(entry) }
    }

    func removeAll() throws {
        let (status, names) = access.names(service)
        if status == errSecItemNotFound { return }
        guard status == errSecSuccess else { throw ChatSignInError.storage }
        for entry in names { try delete(entry) }
    }

    private func delete(_ entry: String) throws {
        let status = access.delete(service, entry)
        guard status == errSecSuccess || status == errSecItemNotFound || Self.belongsToAnotherBuild(status) else { throw ChatSignInError.storage }
        // An entry this build can read is its own, so it must really be gone.
        if status != errSecSuccess, access.read(service, entry).status == errSecSuccess { throw ChatSignInError.storage }
    }

    /// The code hash of the running app, which is what macOS compares for an unsigned one.
    static let currentBuild: String = {
        var code: SecCode?, file: SecStaticCode?, info: CFDictionary?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
              SecCodeCopyStaticCode(code, [], &file) == errSecSuccess, let file,
              SecCodeCopySigningInformation(file, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let hash = (info as? [String: Any])?[kSecCodeInfoUnique as String] as? Data else { return "unknown" }
        return hash.map { String(format: "%02x", $0) }.joined()
    }()
}

extension ChatKeychainEntries.Access {
    static let system = Self(read: { service, name in
        var item = query(service, name)
        item[kSecReturnData as String] = true
        item[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = quietly { SecItemCopyMatching(item as CFDictionary, &result) }
        return (status, result as? Data)
    }, write: { service, name, data in
        quietly {
            let update = SecItemUpdate(query(service, name) as CFDictionary, [kSecValueData as String: data] as CFDictionary)
            guard update == errSecItemNotFound else { return update }
            var item = query(service, name)
            item[kSecValueData as String] = data
            item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            return SecItemAdd(item as CFDictionary, nil)
        }
    }, delete: { service, name in
        quietly { SecItemDelete(query(service, name) as CFDictionary) }
    }, names: { service in
        var item = query(service, nil)
        item[kSecReturnAttributes as String] = true
        item[kSecMatchLimit as String] = kSecMatchLimitAll
        var result: CFTypeRef?
        let status = quietly { SecItemCopyMatching(item as CFDictionary, &result) }
        return (status, (result as? [[String: Any]] ?? []).compactMap { $0[kSecAttrAccount as String] as? String })
    })

    private static func query(_ service: String, _ name: String?) -> [String: Any] {
        var query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service]
        if let name { query[kSecAttrAccount as String] = name }
        return query
    }

    private static let lock = NSLock()
    /// The switch covers the whole process, so only one call at a time may use it. A locked Keychain is the one
    /// case where the question is about the Keychain itself, as in any other app, and may be asked.
    private static func quietly<T>(_ body: () -> T) -> T {
        lock.lock(); defer { lock.unlock() }
        var state = SecKeychainStatus()
        guard SecKeychainGetStatus(nil, &state) == errSecSuccess, state & kSecUnlockStateStatus != 0 else { return body() }
        SecKeychainSetUserInteractionAllowed(false)
        defer { SecKeychainSetUserInteractionAllowed(true) }
        return body()
    }
}
