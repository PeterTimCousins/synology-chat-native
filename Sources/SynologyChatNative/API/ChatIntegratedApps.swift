import Foundation

/// A Synology application connected to Chat by the server itself. It is only listed, never edited.
struct ChatIntegratedApp: Decodable, Identifiable, Equatable {
    let app_id: String
    let title: String
    let desc: String?
    var id: String { app_id }

    enum CodingKeys: String, CodingKey { case app_id, title, desc }
    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        app_id = try fields.decode(String.self, forKey: .app_id)
        guard !app_id.isEmpty else { throw ChatAPIError.invalidResponse }
        title = (try? fields.decode(String.self, forKey: .title)).flatMap(Self.readable) ?? app_id
        desc = (try? fields.decode(String.self, forKey: .desc)).flatMap(Self.readable)
    }

    /// The server sends "app:section:key:English text". Only the web desktop can look the key up,
    /// so use the text after it, and never show a bare key.
    static func readable(_ value: String) -> String? {
        let parts = value.split(separator: ":", omittingEmptySubsequences: false)
        let isKey = parts.count >= 3 && parts.prefix(3).allSatisfy { !$0.isEmpty && !$0.contains(where: \.isWhitespace) }
        let text = isKey ? parts.dropFirst(3).joined(separator: ":") : value
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

extension ChatAPIClient {
    func integratedApps() async throws -> [ChatIntegratedApp] {
        struct List: Decodable { let apps: [ChatIntegratedApp] }
        let list: List = try await perform(requestForCall(api: "SYNO.Chat.App", method: "list", version: 2))
        guard list.apps.count <= 1000, Set(list.apps.map(\.id)).count == list.apps.count else { throw ChatAPIError.invalidResponse }
        return list.apps
    }

    func integratedAppIcon(_ id: String) async throws -> Data {
        let limit = 2 * 1024 * 1024
        let request = try requestForCall(api: "SYNO.Chat.App", method: "icon", version: 2, parameters: ["app_id": .string(id), "type": .string("S")])
        let (stream, response) = try await network.bytes(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200, http.mimeType?.hasPrefix("image/") == true,
              response.expectedContentLength <= limit else { throw ChatAPIError.invalidResponse }
        var result = Data()
        for try await byte in stream {
            guard result.count < limit else { throw ChatAPIError.invalidResponse }
            result.append(byte)
            if result.count & 4095 == 0 { try Task.checkCancellation() }
        }
        guard !result.isEmpty else { throw ChatAPIError.invalidResponse }
        return result
    }
}
