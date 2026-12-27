import Foundation
import XCTest
@testable import SynologyChatNative

/// One local account with changeable answers. Nothing here opens a network connection.
@MainActor final class SessionTestServer {
    static let me: [String: Any] = ["user_id": 10, "username": "synthetic", "nickname": "Synthetic", "type": "human", "human_type": "dsm"]
    var users: [[String: Any]] = [SessionTestServer.me]
    var channels: [[String: Any]] = [
        SessionTestServer.channel(5, type: "synobot", more: ["creator_id": 10]),
        SessionTestServer.channel(23), SessionTestServer.channel(24)
    ]
    var members: [Int: [Int]] = [:]
    var posts: [Int: [[String: Any]]] = [:]
    var acls: [String]? = []
    var version = "1.0"
    var login: [String: Any] = ["success": false, "error": ["code": 102]]
    /// What each new socket says after opening; the usual greeting makes it live.
    var greeting: [String]?
    var sockets: [SessionTestSocket] = []
    var versionsOffered: [String] = []
    var calls: [String] = []
    /// Fails every request, as if the Mac or the server were offline.
    var unreachable = false
    var refusal: Int?
    /// Refuses only this "api.method", with this code.
    var refusals: [String: Int] = [:]
    /// Messages that were deleted. The server refuses every read that names one, also as the place to read around.
    var gone: Set<Int> = []
    var searchResults: [[String: Any]] = []
    /// Answers "api.method" from the request's own fields. Nil falls back to the ordinary answer.
    var answers: [String: ([String: String]) -> [String: Any]?] = [:]
    /// Answers one test needs beyond the ordinary ones, with the names of any further APIs.
    var extraAPIs: [String] = []
    var respond: ((_ call: String, _ fields: [String: String]) -> [String: Any]?)?
    /// The contents of each attachment, by message.
    var files: [Int: Data] = [:]
    /// Keeps a request waiting for its answer for as long as this returns true.
    var holds: ((_ call: String, _ fields: [String: String]) -> Bool)?

    static func channel(_ id: Int, type: String = "public", more: [String: Any] = [:]) -> [String: Any] {
        ["channel_id": id, "name": "Channel \(id)", "type": type, "encrypted": false, "unread": 0, "is_joined": true]
            .merging(more) { _, new in new }
    }
    static func post(_ id: Int, in channel: Int, thread: Int = 0, replies: Int = 0) -> [String: Any] {
        ["post_id": id, "channel_id": channel, "creator_id": 10, "type": "normal", "message": "Message \(id)",
         "thread_id": thread, "comment_count": replies, "create_at": id, "update_at": 0]
    }

    func model(draftStore: NativeDraftStore? = nil, encryption: ChatEncryptionSession? = nil,
               lastConversations: NativeLastConversations? = nil, sessionRestore: NativeSessionRestore? = nil) -> NativeChatPreviewModel {
        SessionTestProtocol.server = self
        func network() -> URLSession {
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [SessionTestProtocol.self]
            return URLSession(configuration: config)
        }
        return NativeChatPreviewModel(restoreNotificationPreference: false, encryption: encryption, makeClient: { session in
            try ChatAPIClient(session: session, network: network(), makeAttachmentNetwork: network)
        }, makeLiveConnection: { session, version in
            self.versionsOffered.append(version)
            return ChatLiveConnection(session: session, version: version, makeSocket: { _ in
                let socket = SessionTestSocket(greeting: self.greeting)
                self.sockets.append(socket)
                return socket
            })
        }, draftStore: draftStore, notificationDefaults: nil, lastConversations: lastConversations, sessionRestore: sessionRestore)
    }
    static func account(_ username: String = "synthetic") -> ChatAccount {
        .init(session: .init(baseURL: URL(string: "https://synthetic-chat.invalid")!, sid: "synthetic",
            synoToken: "synthetic"), username: username, importedFromOfficialApp: false)
    }
    func connect(_ model: NativeChatPreviewModel, username: String = "synthetic") async {
        await model.connect(using: Self.account(username))
    }

    func wait(_ what: String, file: StaticString = #filePath, line: UInt = #line, _ condition: () -> Bool) async throws {
        for _ in 0..<1000 {
            if condition() { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("Timed out: " + what, file: file, line: line)
    }
    /// Long enough for anything that was wrongly started to arrive.
    func settle() async throws { try await Task.sleep(nanoseconds: 400_000_000) }

    fileprivate func answer(_ api: String, _ fields: [String: String]) -> [String: Any] {
        if api == "SYNO.API.Info" {
            let names = ["SYNO.Chat.User", "SYNO.Chat.Channel", "SYNO.Chat.Channel.Member", "SYNO.Chat.Misc", "SYNO.Chat.Post", "SYNO.Chat.Channel.Chatbot", "SYNO.API.Auth"] + extraAPIs
            return success(Dictionary(uniqueKeysWithValues: names.map {
                ($0, ["path": "entry.cgi", "minVersion": 1, "maxVersion": 8, "requestFormat": "JSON"] as [String: Any])
            }))
        }
        if api == "config" { return ["libs.skip.js": ["SYNO.SDS.Chat.SocketIO": ["version": version]]] }
        let method = fields["method"] ?? ""
        calls.append(api + "." + method)
        if let refusal { return ["success": false, "error": ["code": refusal]] }
        if api.hasPrefix("SYNO.Chat.Post"), let id = Int(fields["post_id"] ?? ""), gone.contains(id) || gone.contains(Int(fields["thread_id"] ?? "") ?? 0) {
            return ["success": false, "error": ["code": 402]]
        }
        if let code = refusals[api + "." + method] { return ["success": false, "error": ["code": code]] }
        if let data = answers[api + "." + method]?(fields) { return success(data) }
        if let special = respond?(api + "." + method, fields) { return success(special) }
        switch api + "." + method {
        case "SYNO.Chat.User.list": return success(["users": users])
        case "SYNO.Chat.User.login": return login
        case "SYNO.API.Auth.logout": return ["success": true]
        case "SYNO.Chat.Channel.list": return success(["channels": channels])
        case "SYNO.Chat.Channel.Member.get": return success(["user_ids": members[Int(fields["channel_id"] ?? "") ?? 0] ?? []])
        case "SYNO.Chat.Channel.Chatbot.list_blocked": return success(["blocked_user_ids": [Int]()])
        case "SYNO.Chat.Misc.acl":
            guard let acls else { return ["success": false, "error": ["code": 100]] }
            return success(["acls": acls.map { ["acl_name": $0, "allow": true] }])
        case "SYNO.Chat.Post.search": return success(["search_results": searchResults, "total": searchResults.count])
        case "SYNO.Chat.Post.list":
            let thread = Int(fields["thread_id"] ?? "") ?? 0
            let rows = (posts[Int(fields["channel_id"] ?? "") ?? 0] ?? []).filter { row in
                let owner = row["thread_id"] as? Int ?? 0
                return thread > 0 ? owner == thread : owner == 0
            }
            return success(["posts": rows])
        default: return ["success": false, "error": ["code": 102]]
        }
    }
    private func success(_ data: [String: Any]) -> [String: Any] { ["success": true, "data": data] }
}

final class SessionTestProtocol: URLProtocol {
    @MainActor static var server: SessionTestServer?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        guard request.url?.host == "synthetic-chat.invalid" else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL)); return
        }
        var data = request.httpBody ?? Data()
        if data.isEmpty, let stream = request.httpBodyStream {
            stream.open(); defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 2048)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count <= 0 { break }
                data.append(contentsOf: buffer.prefix(count))
            }
        }
        // An upload carries its file here instead of fields.
        if request.value(forHTTPHeaderField: "Content-Type")?.hasPrefix("multipart/") == true { data = Data() }
        var query = URLComponents(); query.percentEncodedQuery = String(decoding: data, as: UTF8.self)
        let fields = Dictionary((query.queryItems ?? []).map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { $1 })
        let api = request.url!.lastPathComponent
        let call = api + "." + (fields["method"] ?? "")
        while DispatchQueue.main.sync(execute: { MainActor.assumeIsolated { Self.server?.holds?(call, fields) == true } }) { usleep(10_000) }
        let file: Data? = call == "SYNO.Chat.Post.File.get" ? DispatchQueue.main.sync { MainActor.assumeIsolated {
            Self.server?.calls.append(call); return Self.server?.files[Int(fields["post_id"] ?? "") ?? 0]
        } } : nil
        if let file {
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil,
                headerFields: ["Content-Type": "application/octet-stream", "Content-Disposition": "attachment"])!, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: file)
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        let answer: Data? = DispatchQueue.main.sync { MainActor.assumeIsolated {
            if Self.server?.unreachable == true { return nil }
            return try! JSONSerialization.data(withJSONObject: Self.server?.answer(api, fields) ?? ["success": false])
        } }
        guard let body = answer else { client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet)); return }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil,
            headerFields: ["Content-Type": "application/json"])!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
}

@MainActor final class SessionTestSocket: ChatSocketTransport {
    let messages: AsyncThrowingStream<URLSessionWebSocketTask.Message, Error>
    private let output: AsyncThrowingStream<URLSessionWebSocketTask.Message, Error>.Continuation
    private let greeting: [String]
    init(greeting: [String]?) {
        self.greeting = greeting ?? ["40", #"42["client.init",{"id":"synthetic"}]"#]
        var source: AsyncThrowingStream<URLSessionWebSocketTask.Message, Error>.Continuation!
        messages = AsyncThrowingStream { source = $0 }
        output = source
    }
    func resume() {
        push(#"0{"pingInterval":25000,"pingTimeout":60000}"#)
        greeting.forEach(push)
    }
    func push(_ packet: String) { output.yield(.string(packet)) }
    func send(_ message: URLSessionWebSocketTask.Message) async throws {}
    func cancel() { output.finish(throwing: CancellationError()) }
}
