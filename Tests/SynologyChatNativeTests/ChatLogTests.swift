import XCTest
@testable import SynologyChatNative

@MainActor final class ChatLogTests: XCTestCase {
    private var folder: URL!
    override func setUp() { super.setUp(); folder = FileManager.default.temporaryDirectory.appendingPathComponent("chat-log-" + UUID().uuidString) }
    override func tearDown() { ChatLog.shared = nil; try? FileManager.default.removeItem(at: folder); super.tearDown() }

    private func text(_ log: ChatLog) -> String { log.finish(); return (try? String(contentsOf: log.file, encoding: .utf8)) ?? "" }
    private func begin(limit: Int = 1_000_000) -> ChatLog { let log = ChatLog(folder: folder, limit: limit); ChatLog.shared = log; return log }
    private func request(_ method: String, api: String = "SYNO.Chat.Channel", fields: String = "") throws -> URLRequest {
        var request = URLRequest(url: try XCTUnwrap(URL(string: "https://private-nas.invalid/webapi/entry.cgi/\(api)?_sid=SECRETSID&SynoToken=SECRETTOKEN")))
        request.setValue("application/x-www-form-urlencoded; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data("api=\(api)&channel_id=97\(fields)&method=\(method)&version=4".utf8)
        return request
    }

    func testNothingIsWrittenUntilTheAppStartsTheLog() throws {
        ChatLog.note("Something"); ChatLog.answer(try request("close"), after: 1); ChatLog.unconfirmed(ChatAPIError.connection)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
    }
    func testChangesFailuresAndSlowReadsAreWrittenButOrdinaryReadsAreNot() throws {
        let log = begin()
        ChatLog.answer(try request("close"), after: 0.084)
        ChatLog.answer(try request("list"), after: 0.02)
        ChatLog.answer(try request("list"), after: 7)
        ChatLog.answer(try request("view"), after: 0.02)
        ChatLog.answer(try request("get", api: "SYNO.Chat.Post"), error: ChatAPIError.server(402), after: 0.01)
        ChatLog.answer(try request("get"), error: CancellationError(), after: 0.01)
        let lines = text(log).split(separator: "\n").map { String($0.dropFirst(25)) }
        XCTAssertEqual(lines, ["Channel.close ok (84 ms)", "Channel.list slow (7000 ms)", "Post.get FAILED: the server refused with code 402 (10 ms)"])
    }
    func testAddressSessionAndContentsNeverReachTheLog() throws {
        let log = begin()
        let sent = try request("create", api: "SYNO.Chat.Post", fields: "&message=PRIVATEMESSAGE%26method%3Dfake")
        ChatLog.answer(sent, after: 0.1)
        ChatLog.answer(sent, error: URLError(.timedOut, userInfo: [NSURLErrorFailingURLStringErrorKey: "https://private-nas.invalid"]), after: 60)
        ChatLog.answer(sent, error: NSError(domain: NSCocoaErrorDomain, code: 260, userInfo: [NSFilePathErrorKey: "/Users/private/PRIVATEFILE"]), after: 1)
        ChatLog.unconfirmed(ChatTransferError(message: "PRIVATENAME could not be reached"))
        ChatLog.unconfirmed(ChatTransferError(interfaceKey: "The administrator has hidden %@.", argument: "PRIVATENAME"))
        struct Row: Decodable { let message: Int }
        XCTAssertThrowsError(try JSONDecoder().decode([String: Row].self, from: Data(#"{"PRIVATE NAME":{"message":"PRIVATEMESSAGE"}}"#.utf8))) { ChatLog.note("Read", $0) }
        let written = text(log)
        for secret in ["private", "PRIVATE", "SECRET", "invalid", "97", "fake"] { XCTAssertFalse(written.contains(secret), "\(secret) in: \(written)") }
        XCTAssertTrue(written.contains("Post.create FAILED: network error -1001"))
        XCTAssertTrue(written.contains("NSCocoaErrorDomain 260"))
        XCTAssertTrue(written.contains("different type at ?.message"))
        XCTAssertTrue(written.contains("The administrator has hidden %@."))
    }
    func testUnconfirmedChangeIsWrittenWithItsReason() async throws {
        let log = begin(), server = SessionTestServer()
        server.channels = [SessionTestServer.channel(97, type: "private", more: ["total_member_count": 1])]
        server.acls = ["channel_close"]; server.extraAPIs = ["SYNO.Chat.Archive"]
        let model = server.model(); defer { model.signOutLocally() }
        server.answers["SYNO.Chat.Archive.list_name"] = { _ in ["channel_names": [String]()] }
        server.answers["SYNO.Chat.Channel.get"] = { _ in ["channel": server.channels[0]] }
        server.answers["SYNO.Chat.Channel.close"] = { _ in [:] }
        await server.connect(model)
        try await server.wait("live") { model.connected && model.liveStatus == .live }
        let review = try await model.prepareChannelClose(channelID: 97)
        do { _ = try await model.closeChannel(review); XCTFail("A listed channel is not closed") } catch { }
        let written = text(log)
        XCTAssertTrue(written.contains("Live updates connected"), written)
        XCTAssertTrue(written.contains("Channel.close ok"), written)
        XCTAssertTrue(written.contains("NOT CONFIRMED closeChannel(_:): The channel is still listed."), written)
        XCTAssertFalse(written.contains("Channel 97"), written)
        XCTAssertFalse(written.contains("synthetic"), written)
    }
    func testTheSameLineIsCountedInsteadOfRepeated() throws {
        let log = begin()
        for _ in 0..<500 { ChatLog.note("Live connection lost", URLError(.cannotConnectToHost)) }
        ChatLog.note("Live updates connected")
        let lines = text(log).split(separator: "\n").map { String($0.dropFirst(25)) }
        XCTAssertEqual(lines, ["Live connection lost: network error -1004", "The line above, 499 more times", "Live updates connected"])
    }
    func testTheLogStaysSmallAndIsOnlyReadableByItsOwner() throws {
        let log = begin(limit: 2_000)
        for number in 0..<400 { ChatLog.note("Number", code: number) }
        log.finish()
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.fileSizeKey])
        XCTAssertEqual(files.count, 2)
        for file in files { XCTAssertLessThanOrEqual(try XCTUnwrap(file.resourceValues(forKeys: [.fileSizeKey]).fileSize), 2_000) }
        XCTAssertTrue(text(log).contains("Number 399"))
        let mode = try FileManager.default.attributesOfItem(atPath: log.file.path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o600)
    }
    func testARunThatDidNotQuitIsMentionedByTheNextOne() {
        ChatLog.start(folder: folder, version: "1"); ChatLog.quit()
        ChatLog.start(folder: folder, version: "2"); ChatLog.shared?.finish()
        XCTAssertFalse(text(ChatLog.shared!).contains("did not quit"))
        ChatLog.start(folder: folder, version: "3")
        let written = text(ChatLog.shared!)
        XCTAssertEqual(written.components(separatedBy: "did not quit normally").count, 2, written)
        XCTAssertTrue(written.contains("Started version 3 on macOS"))
    }
}
