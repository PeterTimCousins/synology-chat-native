import Foundation

/// Reads for the attachment review. Nothing here sends a file.
extension ChatAPIClient {
    /// In bytes. Zero means that the server sets no limit.
    func attachmentSizeLimit() async throws -> Int64 {
        struct Settings: Decodable { let file_size_limit: Double? }
        let settings: Settings = try await perform(requestForCall(api: "SYNO.Chat.Admin.Setting", method: "get", version: 5))
        let megabytes = settings.file_size_limit ?? 0
        guard megabytes.isFinite, megabytes >= 0, megabytes < Double(Int64.max) / (1024 * 1024) else { throw ChatAPIError.invalidResponse }
        return Int64(megabytes * 1024 * 1024)
    }

    static let maximumNASThumbnailBytes = 4 * 1024 * 1024
    /// The preview the server already makes for a picture in its file browser.
    func nasThumbnail(path: String) async throws -> Data {
        guard ChatNASFile.validPath(path), NativeAttachmentImageLoader.supports(URL(fileURLWithPath: path)) else { throw ChatAPIError.invalidResponse }
        let request = try requestForCall(api: "SYNO.Core.File.Thumbnail", method: "get", version: 1,
                                         parameters: ["path": .string(path), "size": .string("medium")])
        let bytes: URLSession.AsyncBytes, response: URLResponse
        do { (bytes, response) = try await network.bytes(for: request) }
        catch { throw ChatAPIError.connection }
        // A refusal is a JSON envelope with the same status code.
        guard let http = response as? HTTPURLResponse, http.statusCode == 200, http.mimeType?.hasPrefix("image/") == true,
              response.expectedContentLength <= Int64(Self.maximumNASThumbnailBytes) else {
            bytes.task.cancel()
            throw ChatAPIError.invalidResponse
        }
        var data = Data()
        for try await byte in bytes {
            guard data.count < Self.maximumNASThumbnailBytes else { bytes.task.cancel(); throw ChatAPIError.invalidResponse }
            data.append(byte)
        }
        return data
    }
}
