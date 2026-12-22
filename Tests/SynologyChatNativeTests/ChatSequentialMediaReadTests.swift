import XCTest
@testable import SynologyChatNative

final class ChatSequentialMediaReadTests: XCTestCase {
    private func response(_ headers: [String: String] = [:]) -> HTTPURLResponse {
        HTTPURLResponse(url: URL(string: "https://fixture.invalid/file")!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers)!
    }

    func testPrefixCanPlayBeforeEOFAndCancelledSeekDoesNotStopTheDownload() async throws {
        let source = ChatSequentialMediaRead(total: 8) { XCTFail("Unexpected transfer failure") }
        let session = URLSession(configuration: .ephemeral)
        defer { source.cancel(); session.invalidateAndCancel() }
        XCTAssertTrue(try source.adopt(response(), session: session, task: session.dataTask(with: response().url!)))
        XCTAssertFalse(try source.adopt(response(), session: session, task: session.dataTask(with: response().url!)))
        let head = try ChatMediaByteRange(offset: 0, length: 3, total: 8)
        let tail = try ChatMediaByteRange(offset: 6, length: 2, total: 8)
        let seek = Task { try await source.read(tail) }
        source.append(Data("abc".utf8))
        let first = try await source.read(head)
        XCTAssertEqual(first, Data("abc".utf8))
        seek.cancel()
        do { _ = try await seek.value; XCTFail("Cancelled seek completed") } catch is CancellationError { }
        source.append(Data("defgh".utf8))
        source.end(session, error: nil)
        let last = try await source.read(tail)
        let replay = try await source.read(head)
        XCTAssertEqual(last, Data("gh".utf8))
        XCTAssertEqual(replay, first)
        source.cancel()
        do { _ = try await source.read(head); XCTFail("Retired file still readable") } catch is CancellationError { }
    }

    func testBodyMustMatchDeclaredSizeAndOutstandingReadersReceiveFailure() async throws {
        for body in ["abc", "abcdef"] {
            let failed = expectation(description: "Transfer rejected")
            let source = ChatSequentialMediaRead(total: 4) { failed.fulfill() }
            let session = URLSession(configuration: .ephemeral)
            XCTAssertTrue(try source.adopt(response(["Content-Length": "4"]), session: session, task: session.dataTask(with: response().url!)))
            let tail = try ChatMediaByteRange(offset: 3, length: 1, total: 4)
            let seek = Task { try await source.read(tail) }
            source.append(Data(body.utf8))
            source.end(session, error: nil)
            await fulfillment(of: [failed], timeout: 1)
            do { _ = try await seek.value; XCTFail("Incorrect length accepted") }
            catch { XCTAssertEqual(error as? ChatMediaRangeReadError, .invalidResponse) }
            source.cancel()
        }
    }

    func testRejectsEncodedPartialAndMismatchedFullResponsesBeforeOpeningFile() {
        let source = ChatSequentialMediaRead(total: 8) {}
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        for headers in [["Content-Encoding": "gzip"], ["Content-Length": "7"], ["Content-Length": "+8"], ["Content-Range": "bytes 0-7/8"]] {
            XCTAssertThrowsError(try source.adopt(response(headers), session: session, task: session.dataTask(with: response().url!)))
            XCTAssertFalse(source.started)
        }
    }
}
