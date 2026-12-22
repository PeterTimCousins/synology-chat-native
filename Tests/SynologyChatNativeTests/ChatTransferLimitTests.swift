import XCTest
@testable import SynologyChatNative

/// Whole files may take up to a day; previews and ordinary calls keep their short limits.
final class ChatTransferLimitTests: XCTestCase {
    override func setUp() { super.setUp(); TransferLimitStub.idleLimits = [:] }
    private func client(_ note: @escaping (URLSessionConfiguration) -> Void) async throws -> ChatAPIClient {
        func network() -> URLSession {
            let config = URLSessionConfiguration.ephemeral; config.protocolClasses = [TransferLimitStub.self]
            config.timeoutIntervalForRequest = 30; config.timeoutIntervalForResource = 45
            return URLSession(configuration: config)
        }
        let api = try ChatAPIClient(session: .init(baseURL: URL(string: "https://transfer-limit.invalid")!, sid: "s", synoToken: "s"), network: network(), makeAttachmentNetwork: network)
        try await api.discover(); api.debugTransferConfiguration = note; return api
    }
    func testWholeFilesGetADayAndPreviewsStayBounded() async throws {
        var limits: [[TimeInterval]] = []
        let api = try await client { limits.append([$0.timeoutIntervalForRequest, $0.timeoutIntervalForResource]) }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("synthetic.txt"); try Data("Synthetic".utf8).write(to: file)

        _ = try? await api.uploadAttachment(channelID: 23, file: file, caption: "", connectionID: "s")
        try? await api.saveAttachment(postID: 7, to: folder.appendingPathComponent("saved.txt"))
        XCTAssertEqual(limits, [[60, 86_400], [60, 86_400]])
        limits = []
        _ = try? await api.snippetText(postID: 7)
        _ = try? await api.encryptedImageData(postID: 7, key: Data(repeating: 1, count: 32))
        XCTAssertEqual(limits, [[60, 3600], [60, 3600]])
    }
    func testOnlyTheNASCopyCallWaitsForTheCopy() async throws {
        var limits: [[TimeInterval]] = []
        let api = try await client { limits.append([$0.timeoutIntervalForRequest, $0.timeoutIntervalForResource]) }
        let file = try JSONDecoder().decode(ChatNASFile.self, from: Data(#"{"path":"/Synthetic/synthetic.txt","name":"synthetic.txt","isdir":false,"additional":{"size":4,"time":{"mtime":1000,"ctime":1000},"perm":{"acl":{"read":true}},"type":"txt"}}"#.utf8))
        let post = try await api.sendNASFile(file, channelID: 23, caption: "", connectionID: "s", threadID: 0)
        XCTAssertEqual(post.id, 100); XCTAssertEqual(limits, [[86_400, 86_400]])
        XCTAssertEqual(TransferLimitStub.idleLimits["SYNO.Chat.Post"], 86_400)
        XCTAssertNotEqual(TransferLimitStub.idleLimits["SYNO.API.Info"], 86_400)
        // The client's own session is left as it was for every other call.
        XCTAssertEqual(api.network.configuration.timeoutIntervalForRequest, 30)
        XCTAssertEqual(api.network.configuration.timeoutIntervalForResource, 45)
    }
}

private final class TransferLimitStub: URLProtocol {
    static var idleLimits: [String: TimeInterval] = [:]
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        let api = request.url!.lastPathComponent
        Self.idleLimits[api] = request.timeoutInterval
        let body: String
        switch api {
        case "SYNO.API.Info":
            body = #"{"success":true,"data":{"# + ["SYNO.Chat.Admin.Setting", "SYNO.Chat.Post", "SYNO.Chat.Post.File", "SYNO.Chat.Post.Snippet"]
                .map { "\"\($0)\":" + #"{"path":"entry.cgi","minVersion":1,"maxVersion":5,"requestFormat":"JSON"}"# }.joined(separator: ",") + "}}"
        case "SYNO.Chat.Admin.Setting": body = #"{"success":true,"data":{"file_size_limit":0}}"#
        default: body = #"{"success":true,"data":{"post_id":100,"channel_id":23,"creator_id":10,"message":"","type":"file","create_at":1000,"thread_id":0,"file_props":{"name":"synthetic.txt","size":4}}}"#
        }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8)); client?.urlProtocolDidFinishLoading(self)
    }
}
