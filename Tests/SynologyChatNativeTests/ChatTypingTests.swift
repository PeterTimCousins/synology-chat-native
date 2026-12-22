import SwiftUI
import XCTest
@testable import SynologyChatNative

@MainActor final class ChatTypingTests: XCTestCase {
    private func event(_ json: String) throws -> ChatLiveEvent {
        guard case .event(let event) = try ChatSocketFrame.parse(#"42["client.channel.typing_v2",\#(json)]"#) else { throw ChatAPIError.invalidResponse }
        return event
    }

    func testEventListsPeopleByThreadAndLeavesOutTheOwner() throws {
        let status = try XCTUnwrap(ChatTypingStatus(event(#"{"channel_id":93,"0":[10,6,6],"100":[7],"bad":[8],"200":"x"}"#)))
        XCTAssertEqual(status.channelID, 93)
        XCTAssertEqual(status.others(inThread: 0, excluding: 10), [6])
        XCTAssertEqual(status.others(inThread: 100, excluding: 10), [7])
        XCTAssertEqual(status.others(inThread: 200, excluding: 10), [])
        XCTAssertEqual(ChatTypingStatus(try event(#"{"channel_id":93}"#))?.users, [:])
        XCTAssertNil(ChatTypingStatus(try event(#"{"0":[6]}"#)))
        XCTAssertNil(ChatTypingStatus(ChatLiveEvent(name: "client.channel.update", payload: .object(["channel_id": .integer(93)]))))
    }

    func testWordingNamesOnePersonAndCountsMore() {
        let names: [Int64: String] = [6: "Alex 100% Møller"]
        XCTAssertNil(NativeTypingPresence.text(for: [], names: names))
        XCTAssertEqual(NativeTypingPresence.text(for: [6], names: names), "Alex 100% Møller is typing…")
        XCTAssertEqual(NativeTypingPresence.text(for: [9], names: names), "1 person is typing…")
        XCTAssertEqual(NativeTypingPresence.text(for: [6, 9], names: names), "2 people are typing…")
    }

    private func wait(_ seconds: TimeInterval) async throws { try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000)) }

    func testReporterStartsOnceRepeatsWhileEditingAndClearsWhenIdle() async throws {
        var sent: [ChatTypingReporter.Signal] = []
        let reporter = ChatTypingReporter(interval: 0.4) { sent.append($0); return true }
        reporter.open(channel: 93, draft: "Saved draft")
        reporter.edited(channel: 93, text: "Saved draft", focused: true)
        XCTAssertEqual(sent, [], "A restored draft is not typing")
        reporter.edited(channel: 93, text: "Saved draft!", focused: true)
        reporter.edited(channel: 93, text: "Saved draft!!", focused: true)
        XCTAssertEqual(sent, [.typing(thread: 0)])
        try await wait(0.25)
        reporter.edited(channel: 93, text: "Saved draft!!!", focused: true)
        try await wait(0.3)
        XCTAssertEqual(sent, [.typing(thread: 0), .typing(thread: 0)])
        try await wait(0.5)
        XCTAssertEqual(sent, [.typing(thread: 0), .typing(thread: 0), .clear])
        reporter.stop()
        XCTAssertEqual(sent.count, 3, "Nothing is left to clear")
    }

    func testReporterClearsOnSendBlurAndConversationChangeAndIgnoresUnfocusedEdits() {
        var sent: [ChatTypingReporter.Signal] = []
        let reporter = ChatTypingReporter { sent.append($0); return true }
        reporter.open(channel: 93, draft: "")
        reporter.edited(channel: 93, text: "Inserted by a menu", focused: false)
        XCTAssertEqual(sent, [])
        reporter.edited(channel: 93, text: "a", focused: true)
        reporter.edited(channel: 93, text: "", focused: true)
        XCTAssertEqual(sent, [.typing(thread: 0), .clear])
        reporter.edited(channel: 93, text: "b", focused: true)
        reporter.stop()
        XCTAssertEqual(sent.suffix(2), [.typing(thread: 0), .clear])
        reporter.edited(channel: 93, text: "bc", focused: true)
        reporter.open(channel: 94, draft: "Other draft")
        reporter.edited(channel: 94, text: "Other draft", focused: true)
        XCTAssertEqual(sent.count, 6)
        XCTAssertEqual(sent.last, .clear)
        // A late edit from another conversation only establishes what is on screen.
        reporter.edited(channel: 95, text: "Loaded", focused: true)
        XCTAssertEqual(sent.count, 6)
    }

    func testReporterTriesAgainAfterTheServerCouldNotAcceptIt() {
        var ready = false, sent = 0
        let reporter = ChatTypingReporter { _ in if ready { sent += 1 }; return ready }
        reporter.open(channel: 93, draft: "")
        reporter.edited(channel: 93, text: "a", focused: true)
        ready = true
        reporter.stop()
        XCTAssertEqual(sent, 0, "Never reported, so nothing to clear")
        reporter.edited(channel: 93, text: "ab", focused: true)
        XCTAssertEqual(sent, 1)
    }

    // MARK: Model against a synthetic server

    private var socket: TypingSocket!
    private func connected() async throws -> NativeChatPreviewModel {
        TypingProtocol.reset()
        socket = TypingSocket()
        let socket = self.socket!
        let model = NativeChatPreviewModel(restoreNotificationPreference: false, makeClient: { session in
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [TypingProtocol.self]
            return try ChatAPIClient(session: session, network: URLSession(configuration: config))
        }, makeLiveConnection: { session, version in
            ChatLiveConnection(session: session, version: version, makeSocket: { _ in socket })
        }, notificationDefaults: nil)
        await model.connect(using: .init(session: .init(baseURL: URL(string: "https://typing.invalid")!, sid: "synthetic", synoToken: "synthetic"),
                                         username: "synthetic", importedFromOfficialApp: false))
        try await until { model.liveStatus == .live }
        model.selection = 93
        model.loadSelection(); await model.historyTask?.value
        addTeardownBlock { @MainActor in model.signOutLocally() }
        return model
    }
    private func until(_ message: String = "Timed out", _ condition: () -> Bool) async throws {
        for _ in 0..<200 { if condition() { return }; try await wait(0.01) }
        XCTFail(message)
    }
    private var typingFrames: [String] { socket.sent.filter { $0.contains("typing") } }

    func testTypingIsSentOnlyAfterTheServerEnteredTheConversationOnScreen() async throws {
        let model = try await connected()
        model.draft = "a"; model.composerEdited(focused: true)
        try await wait(0.05)
        XCTAssertEqual(typingFrames, [], "The connection has not entered a conversation")

        model.updateReadingVisibility(active: true, atBottom: true)
        try await until("Never entered") { TypingProtocol.entered == [93] }
        try await wait(0.05)
        model.draft = "ab"; model.composerEdited(focused: true)
        try await until { self.typingFrames == [#"42["client.user.typing",0]"#] }

        model.selection = 94
        try await until { self.typingFrames.last == #"42["client.user.clear_typing"]"# }
        // The server still has this connection in the first conversation.
        model.draft = "Meant for the other conversation"; model.composerEdited(focused: true)
        model.draft += "!"; model.composerEdited(focused: true)
        try await wait(0.05)
        XCTAssertEqual(typingFrames.count, 2)
        XCTAssertEqual(TypingProtocol.creates, 0)
    }

    func testIncomingTypingUpdatesOnlyTheOpenConversationWithoutReloadingTheSidebar() async throws {
        let model = try await connected()
        try await wait(0.4)
        let reads = TypingProtocol.channelReads
        socket.emit(#"42["client.channel.typing_v2",{"channel_id":94,"0":[6]}]"#)
        socket.emit(#"42["client.channel.typing_v2",{"channel_id":93,"0":[6,10]}]"#)
        try await until { model.typing.status?.channelID == 93 }
        XCTAssertEqual(model.typing.status?.others(inThread: 0, excluding: model.userID), [6])
        socket.emit(#"42["client.channel.typing_v2",{"channel_id":93,"0":[]}]"#)
        try await until { model.typing.status?.users.isEmpty == true }
        try await wait(0.4)
        XCTAssertEqual(TypingProtocol.channelReads, reads, "Typing must not reload conversations")

        socket.emit(#"42["client.channel.typing_v2",{"channel_id":93,"0":[6]}]"#)
        try await until { model.typing.status?.users.isEmpty == false }
        model.selection = 94
        XCTAssertNil(model.typing.status)
        model.typing.update(.init(channelID: 94, users: [0: [6]]))
        model.liveStatus = .reconnecting
        XCTAssertNil(model.typing.status, "A dropped connection cannot say who is typing")
    }

    /// Set NATIVE_TYPING_EVIDENCE to a folder to keep the rendered windows.
    func testLineAppearsBelowTheComposerWithoutMovingTheConversation() async throws {
        for (name, native) in [("standard", false), ("native", true)] {
            let model = try await NativeTimelineChecks.makeModel(actions: false)
            defer { model.signOutLocally() }
            for _ in 0..<100 where model.posts.isEmpty { try await wait(0.01) }
            let channel = try XCTUnwrap(model.selection)
            let base = NativeChatPreviewView(model: model, appearancePreferences: .init(defaults: nil))
            let host = NSHostingView(rootView: (native ? base.usingNativeVirtualTimeline() : base).environment(\.accessibilityEnabled, true))
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 640), styleMask: [], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false; window.alphaValue = 0; window.contentView = host; window.orderBack(nil)
            defer { window.orderOut(nil); window.contentView = nil; window.close() }
            func settle() async throws { for _ in 0..<15 { host.layoutSubtreeIfNeeded(); try await wait(0.015) } }
            func pixels() throws -> NSBitmapImageRep {
                let image = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: image); return image
            }
            try await settle()
            let before = try pixels()
            model.typing.update(.init(channelID: channel, users: [0: [6]]))
            try await settle()
            let during = try pixels()
            var changed: [Int] = []
            for y in 0..<before.pixelsHigh {
                for x in stride(from: 0, to: before.pixelsWide, by: 2) where before.colorAt(x: x, y: y) != during.colorAt(x: x, y: y) { changed.append(y); break }
            }
            let scale = Double(before.pixelsHigh) / 640
            let first = Double(try XCTUnwrap(changed.first, name)) / scale, last = Double(try XCTUnwrap(changed.last)) / scale
            XCTAssertGreaterThan(first, 640 - 25 - Double(NativeChatMetrics.pageMargin), "\(name): only the space below the composer may change")
            XCTAssertLessThan(last - first, 16, name)
            model.typing.update(.init(channelID: channel, users: [55: [6]]))
            try await settle()
            XCTAssertEqual(try pixels().tiffRepresentation, before.tiffRepresentation, "\(name): a reply being typed is not shown here")
            if let folder = ProcessInfo.processInfo.environment["NATIVE_TYPING_EVIDENCE"] {
                try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
                try XCTUnwrap(during.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: folder).appendingPathComponent(name + ".png"))
            }
        }
    }
}

@MainActor private final class TypingSocket: ChatSocketTransport {
    let messages: AsyncThrowingStream<URLSessionWebSocketTask.Message, Error>
    private let output: AsyncThrowingStream<URLSessionWebSocketTask.Message, Error>.Continuation
    var sent: [String] = []
    init() {
        var source: AsyncThrowingStream<URLSessionWebSocketTask.Message, Error>.Continuation!
        messages = AsyncThrowingStream { source = $0 }; output = source
    }
    func resume() {
        for text in [#"0{"pingInterval":25000,"pingTimeout":60000}"#, "40", #"42["client.init",{"id":"typing-socket"}]"#] { emit(text) }
    }
    func emit(_ text: String) { output.yield(.string(text)) }
    func send(_ message: URLSessionWebSocketTask.Message) async throws { if case .string(let text) = message { sent.append(text) } }
    func cancel() { output.finish(throwing: CancellationError()) }
}

private final class TypingProtocol: URLProtocol {
    private static let lock = NSLock()
    private static var _entered: [Int] = [], _reads = 0, _creates = 0
    static var entered: [Int] { lock.withLock { _entered } }
    static var channelReads: Int { lock.withLock { _reads } }
    static var creates: Int { lock.withLock { _creates } }
    static func reset() { lock.withLock { _entered = []; _reads = 0; _creates = 0 } }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        let path = request.url!.lastPathComponent
        var data = request.httpBody ?? Data()
        if data.isEmpty, let stream = request.httpBodyStream {
            stream.open(); defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 2048)
            while stream.hasBytesAvailable { let n = stream.read(&buffer, maxLength: buffer.count); if n <= 0 { break }; data.append(contentsOf: buffer.prefix(n)) }
        }
        var query = URLComponents(); query.percentEncodedQuery = String(decoding: data, as: UTF8.self)
        let fields = Dictionary((query.queryItems ?? []).map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { $1 })
        let channels: [[String: Any]] = [93, 94].map { ["channel_id": $0, "name": "Synthetic \($0)", "type": "public", "encrypted": false, "unread": 0, "is_joined": true] }
        switch path {
        case "config": finish(["libs.skip.js": ["SYNO.SDS.Chat.SocketIO": ["version": "synthetic"]]])
        case "SYNO.API.Info":
            finish(["success": true, "data": Dictionary(uniqueKeysWithValues: ["SYNO.Chat.User", "SYNO.Chat.Channel", "SYNO.Chat.Misc", "SYNO.Chat.Post"].map {
                ($0, ["path": "entry.cgi", "minVersion": 1, "maxVersion": 8, "requestFormat": "JSON"] as [String: Any]) })])
        case "SYNO.Chat.User": finish(["success": true, "data": ["users": [["user_id": 10, "username": "synthetic", "nickname": "Synthetic owner", "type": "human", "human_type": "dsm"]]]])
        case "SYNO.Chat.Misc": finish(["success": true, "data": ["acls": []]])
        case "SYNO.Chat.Channel":
            if fields["method"] == "enter" { Self.lock.withLock { Self._entered.append(Int(fields["channel_id"] ?? "") ?? -1) } }
            if fields["method"] == "list" { Self.lock.withLock { Self._reads += 1 } }
            finish(["success": true, "data": ["channels": channels]])
        case "SYNO.Chat.Post":
            if fields["method"] == "create" { Self.lock.withLock { Self._creates += 1 } }
            finish(["success": true, "data": ["posts": [["post_id": 100, "channel_id": Int(fields["channel_id"] ?? "93") ?? 93, "creator_id": 6, "type": "normal", "message": "Hello", "thread_id": 0, "create_at": 100, "update_at": 0]]]])
        default: finish(["success": false, "error": ["code": 102]])
        }
    }
    private func finish(_ value: [String: Any]) {
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: try! JSONSerialization.data(withJSONObject: value)); client?.urlProtocolDidFinishLoading(self)
    }
}
