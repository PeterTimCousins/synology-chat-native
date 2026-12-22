import CryptoKit
import Foundation
import IOKit
import Security

/// The server's record that this Mac already passed two-step verification for one
/// account. It replaces the code, so it is kept as carefully as a session.
struct ChatDeviceTrust: Codable, Equatable {
    let deviceID: String
    /// The server ties the ID to the name it was issued for, so both are sent together.
    let deviceName: String

    /// One entry per server and account. A QuickConnect NAS keeps its entry when
    /// the route to it changes; the account name includes any guest prefix.
    static func key(for server: ChatResolvedServer, username: String) -> String {
        let place: String
        if let identity = server.quickConnectIdentity { place = "quickconnect:" + identity.lowercased() }
        else {
            var path = server.baseURL.path
            while path.hasSuffix("/") { path.removeLast() }
            place = "\(server.baseURL.host?.lowercased() ?? ""):\(server.baseURL.port ?? 443)\(path)"
        }
        return place + "|" + username.lowercased()
    }

    /// Stable for this Mac without revealing its hardware ID. The prefix keeps the
    /// name different from the official client's, so neither replaces the other's trust.
    static func makeDeviceName(machineID: String? = hardwareID()) -> String {
        SHA256.hash(data: Data(("chat-native:" + (machineID ?? UUID().uuidString)).utf8))
            .map { String(format: "%02x", $0) }.joined()
    }

    static func hardwareID() -> String? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPlatformExpertDevice"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        return IORegistryEntryCreateCFProperty(service, kIOPlatformUUIDKey as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? String
    }
}

/// Injected, so tests and fixtures never reach the real Keychain.
protocol ChatDeviceTrustStore {
    func load(_ key: String) async throws -> ChatDeviceTrust?
    func save(_ trust: ChatDeviceTrust, for key: String) async throws
    func remove(_ key: String) async throws
    func removeAll() async throws
}

/// Separate from the saved session, so signing out does not end the trust.
struct ChatDeviceTrustKeychain: ChatDeviceTrustStore {
    static func serviceName(for bundleID: String?) -> String {
        ChatAccountKeychain.serviceName(for: bundleID) + ".device-trust"
    }
    private static let service = serviceName(for: Bundle.main.bundleIdentifier)
    // As for the saved session: Security.framework may wait for an authorization dialog.
    private static let queue = DispatchQueue(label: "com.costwisegroup.synology-chat-native.device-trust")

    private func perform<T>(_ operation: @escaping () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            Self.queue.async { continuation.resume(with: Result { try operation() }) }
        }
    }
    private func query(_ key: String?) -> [String: Any] {
        var query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: Self.service]
        if let key { query[kSecAttrAccount as String] = key }
        return query
    }

    func load(_ key: String) async throws -> ChatDeviceTrust? {
        try await perform {
            var item = query(key)
            item[kSecReturnData as String] = true
            item[kSecMatchLimit as String] = kSecMatchLimitOne
            var result: CFTypeRef?
            let status = SecItemCopyMatching(item as CFDictionary, &result)
            if status == errSecItemNotFound { return nil }
            guard status == errSecSuccess, let data = result as? Data else { throw ChatSignInError.storage }
            return try JSONDecoder().decode(ChatDeviceTrust.self, from: data)
        }
    }
    func save(_ trust: ChatDeviceTrust, for key: String) async throws {
        let data = try JSONEncoder().encode(trust)
        try await perform {
            let update = SecItemUpdate(query(key) as CFDictionary, [kSecValueData as String: data] as CFDictionary)
            if update == errSecSuccess { return }
            guard update == errSecItemNotFound else { throw ChatSignInError.storage }
            var item = query(key)
            item[kSecValueData as String] = data
            item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else { throw ChatSignInError.storage }
        }
    }
    func remove(_ key: String) async throws {
        try await perform {
            let status = SecItemDelete(query(key) as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else { throw ChatSignInError.storage }
        }
    }
    func removeAll() async throws {
        try await perform {
            // The macOS login keychain may delete one match at a time.
            for _ in 0..<1000 {
                let status = SecItemDelete(query(nil) as CFDictionary)
                if status == errSecItemNotFound { return }
                guard status == errSecSuccess else { throw ChatSignInError.storage }
            }
            throw ChatSignInError.storage
        }
    }
}
