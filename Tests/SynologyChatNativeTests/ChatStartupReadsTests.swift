import XCTest
@testable import SynologyChatNative

final class ChatStartupReadsTests: XCTestCase {
    private let start = #"{"libs.min.js":{"A":{"depend":[]}},"libs.skip.js":{"SYNO.SDS.Chat.SocketIO":{"version":"2.4.7-22203","depend":["moment"]},"chrono":{"version":"1"#

    func testTheVersionIsReadFromTheStartOfAListThatIsCutOff() {
        XCTAssertEqual(ChatAPIClient.runtimeVersion(inStart: Data(start.utf8)), "2.4.7-22203")
    }
    func testAnIncompleteOrMisplacedEntryIsLeftToTheWholeList() {
        XCTAssertNil(ChatAPIClient.runtimeVersion(inStart: Data(start.prefix(95).utf8)), "The entry is cut off")
        XCTAssertNil(ChatAPIClient.runtimeVersion(inStart: Data(#"{"libs.skip.js":{"x":{"version":"1"}},"other":{"SYNO.SDS.Chat.SocketIO":{"version":"9"}}}"#.utf8)), "Another list")
        XCTAssertNil(ChatAPIClient.runtimeVersion(inStart: Data(#"{"libs.skip.js":{"SYNO.SDS.Chat.SocketIO":{"depend":[]}}}"#.utf8)), "No version")
        XCTAssertNil(ChatAPIClient.runtimeVersion(inStart: Data()))
    }

    func testReadsAtTheSameMomentShareOneRequestAndLaterOnesDoNot() async throws {
        let reads = ChatSharedReads(), counter = Counter(), response = URLResponse()
        let read: @Sendable () async throws -> (Data, URLResponse) = {
            let number = await counter.next()
            try await Task.sleep(nanoseconds: 60_000_000)
            return (Data([UInt8(number)]), response)
        }
        async let first = reads.data(for: "a", read: read)
        async let second = reads.data(for: "a", read: read)
        let both = try await [first.0, second.0]
        XCTAssertEqual(both, [Data([1]), Data([1])])
        let later = try await reads.data(for: "a", read: read).0
        XCTAssertEqual(later, Data([2]), "A finished answer must not be reused")
    }
    func testAReadAfterAChangeDoesNotJoinAnOlderOne() async throws {
        let reads = ChatSharedReads(), counter = Counter(), response = URLResponse()
        let read: @Sendable () async throws -> (Data, URLResponse) = {
            let number = await counter.next()
            try await Task.sleep(nanoseconds: 60_000_000)
            return (Data([UInt8(number)]), response)
        }
        let old = Task { try await reads.data(for: "a", read: read).0 }
        while await counter.value == 0 { await Task.yield() }
        reads.forget("a")
        let new = try await reads.data(for: "a", read: read).0
        let previous = try await old.value
        XCTAssertEqual(previous, Data([1])); XCTAssertEqual(new, Data([2]))
    }
    func testCancellingOneReaderLeavesTheOtherItsAnswer() async throws {
        let reads = ChatSharedReads(), response = URLResponse(), counter = Counter()
        let read: @Sendable () async throws -> (Data, URLResponse) = {
            _ = await counter.next()
            try await Task.sleep(nanoseconds: 60_000_000)
            return (Data([7]), response)
        }
        let cancelled = Task { try await reads.data(for: "a", read: read).0 }
        while await counter.value == 0 { await Task.yield() }
        let other = Task { try await reads.data(for: "a", read: read).0 }
        await Task.yield(); cancelled.cancel()
        let answer = try await other.value
        XCTAssertEqual(answer, Data([7]))
        do { _ = try await cancelled.value; XCTFail("Cancelled") } catch {}
        let requests = await counter.value
        XCTAssertEqual(requests, 1)
    }

    func testReusedDateFormattersKeepEveryFormatApart() throws {
        let display = { (date: String, time: String) throws -> ChatRegionalDisplay in
            .init(personal: try JSONDecoder().decode(ChatDesktopPersonalSettings.self, from: Data(#"{"Personal":{"dateFormat":"\#(date)","timeFormat":"\#(time)"}}"#.utf8)),
                  defaults: try JSONDecoder().decode(ChatRegionalDefaults.self, from: Data(#"{"Session":{}}"#.utf8)))
        }
        let moment = Date(timeIntervalSince1970: 1_700_000_000), utc = TimeZone(secondsFromGMT: 0)!, later = TimeZone(secondsFromGMT: 3600)!
        let a = try display("Y-m-d", "H:i"), b = try display("d/m/Y", "h:i a")
        for _ in 0..<2 {
            XCTAssertEqual(a.format(moment, zone: utc), "2023-11-14 22:13")
            XCTAssertEqual(a.format(moment, zone: later), "2023-11-14 23:13")
            XCTAssertEqual(a.format(moment, dateOnly: true, zone: utc), "2023-11-14")
            XCTAssertEqual(a.format(moment, timeOnly: true, zone: utc, precision: .seconds), "22:13:20")
            XCTAssertEqual(b.format(moment, zone: utc), "14/11/2023 10:13 pm")
            XCTAssertEqual(b.format(moment, timeOnly: true, zone: utc), "10:13 pm")
        }
    }
    private actor Counter { private(set) var value = 0; func next() -> Int { value += 1; return value } }
}
