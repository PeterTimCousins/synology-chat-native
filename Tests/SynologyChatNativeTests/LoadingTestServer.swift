import Foundation
import XCTest
@testable import SynologyChatNative

/// One local account whose answers can be refused, lost or held back. Nothing here opens a network connection.
@MainActor final class LoadingTestServer {
    enum Reply { case data([String: Any]), refused(Int), lost, held }

    var users: [[String: Any]] = [["user_id": 10, "username": "synthetic", "nickname": "Synthetic", "type": "human", "human_type": "dsm",
                                   "user_props": ["description": "", "is_always_offline": false]]]
        + (100..<160).map { ["user_id": $0, "username": "person\($0)", "nickname": "Person \($0)", "type": "human", "human_type": "dsm"] }
    var channels: [[String: Any]] = [LoadingTestServer.channel(23, type: "public", more: ["name": "Team"])]
    var members: [Int: [Int]] = [:]
    var posts: [[String: Any]] = []
    var nameFormat = "nickname"
    /// Answers a request differently, for example `.held`; nil uses the ordinary answer.
    var override: ((String, [String: String]) -> Reply?)?
    var calls: [(name: String, fields: [String: String])] = []
    fileprivate(set) var held: [(request: LoadingTestProtocol, name: String, fields: [String: String])] = []
    private var sockets: [SessionTestSocket] = []

    static func channel(_ id: Int, type: String = "anonymous", more: [String: Any] = [:]) -> [String: Any] {
        ["channel_id": id, "name": "", "type": type, "encrypted": false, "unread": 0, "is_joined": true].merging(more) { _, new in new }
    }
    /// `count` direct conversations, with one other person each. `listed` adds the members to the conversation list.
    func addConversations(_ count: Int, listed: Bool) {
        for index in 0..<count {
            let people = [10, 100 + index]
            members[1000 + index] = people
            channels.append(Self.channel(1000 + index, more: ["total_member_count": 2, "channel_order_time": 5000 - index].merging(listed ? ["members": people] : [:]) { $1 }))
        }
    }
    func count(_ name: String) -> Int { calls.filter { $0.name == name }.count }
    var memberReads: [Int] { calls.filter { $0.name == "SYNO.Chat.Channel.Member.get" }.compactMap { Int($0.fields["channel_id"] ?? "") } }

    func model() -> NativeChatPreviewModel {
        LoadingTestProtocol.server = self
        let model = NativeChatPreviewModel(restoreNotificationPreference: false, makeClient: { session in
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [LoadingTestProtocol.self]
            config.httpMaximumConnectionsPerHost = 32
            return try ChatAPIClient(session: session, network: URLSession(configuration: config))
        }, makeLiveConnection: { session, version in
            ChatLiveConnection(session: session, version: version, makeSocket: { _ in
                let socket = SessionTestSocket(greeting: nil); self.sockets.append(socket); return socket
            })
        }, notificationDefaults: nil)
        return model
    }
    func connect(_ model: NativeChatPreviewModel) async {
        await model.connect(using: .init(session: .init(baseURL: URL(string: "https://loading.invalid")!, sid: "synthetic", synoToken: "synthetic"),
                                         username: "synthetic", importedFromOfficialApp: false))
    }
    func wait(_ what: String, file: StaticString = #filePath, line: UInt = #line, _ condition: () -> Bool) async throws {
        for _ in 0..<600 {
            if condition() { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("Timed out: " + what, file: file, line: line)
    }
    func releaseHeld() {
        let waiting = held; held = []
        for item in waiting { item.request.finish(answer(item.name, item.fields)) }
    }

    fileprivate func reply(_ api: String, _ fields: [String: String], for request: LoadingTestProtocol) {
        if api == "SYNO.API.Info" {
            let names = ["SYNO.Chat.User", "SYNO.Chat.User.Preference", "SYNO.Chat.Channel", "SYNO.Chat.Channel.Member", "SYNO.Chat.Channel.Anonymous", "SYNO.Chat.Channel.Chatbot",
                         "SYNO.Chat.Misc", "SYNO.Chat.Post", "SYNO.Chat.Post.Hashtag", "SYNO.Chat.Admin.Setting"]
            request.finish(.data(Dictionary(uniqueKeysWithValues: names.map {
                ($0, ["path": "entry.cgi", "minVersion": 1, "maxVersion": 8, "requestFormat": "JSON"] as [String: Any])
            })))
            return
        }
        if api == "config" { request.finish(raw: ["libs.skip.js": ["SYNO.SDS.Chat.SocketIO": ["version": "1.0"]]]); return }
        let name = api + "." + (fields["method"] ?? "")
        calls.append((name, fields))
        if let special = override?(name, fields) {
            if case .held = special { held.append((request, name, fields)) } else { request.finish(special) }
        } else { request.finish(answer(name, fields)) }
    }
    private func answer(_ name: String, _ fields: [String: String]) -> Reply {
        switch name {
        case "SYNO.Chat.User.list": return .data(["users": users])
        case "SYNO.Chat.User.Preference.get": return .data(["preferences": ["prefer_user_name_format": nameFormat]])
        case "SYNO.Chat.Channel.list": return .data(["channels": channels])
        case "SYNO.Chat.Channel.Member.get": return .data(["user_ids": members[Int(fields["channel_id"] ?? "") ?? 0] ?? []])
        case "SYNO.Chat.Channel.Chatbot.list_blocked": return .data(["blocked_user_ids": [Int]()])
        case "SYNO.Chat.Misc.acl": return .data(["acls": [["acl_name": "channel_anonymous", "allow": true]]])
        case "SYNO.Chat.Post.list": return .data(["posts": posts.filter { "\($0["channel_id"]!)" == fields["channel_id"] }])
        default: return .refused(102)
        }
    }
}

final class LoadingTestProtocol: URLProtocol, @unchecked Sendable {
    @MainActor static var server: LoadingTestServer?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        guard request.url?.host == "loading.invalid" else { client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL)); return }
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
        var query = URLComponents(); query.percentEncodedQuery = String(decoding: data, as: UTF8.self)
        let fields = Dictionary((query.queryItems ?? []).map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { $1 })
        let api = request.url!.lastPathComponent
        DispatchQueue.main.sync { MainActor.assumeIsolated { Self.server?.reply(api, fields, for: self) } }
    }
    func finish(_ reply: LoadingTestServer.Reply) {
        switch reply {
        case .data(let value): finish(raw: ["success": true, "data": value])
        case .refused(let code): finish(raw: ["success": false, "error": ["code": code]])
        case .lost: client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
        case .held: break
        }
    }
    func finish(raw value: [String: Any]) {
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: try! JSONSerialization.data(withJSONObject: value))
        client?.urlProtocolDidFinishLoading(self)
    }
}
