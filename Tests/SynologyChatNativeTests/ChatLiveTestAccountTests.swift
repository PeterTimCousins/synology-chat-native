import XCTest
@testable import SynologyChatNative

#if DEBUG
final class ChatLiveTestAccountTests: XCTestCase {
    func testLiveChecksNeedTheConfiguredServerAndAccount() throws {
        let server = [ChatLiveTestAccount.serverKey: "https://NAS.example.test:5001"]
        func matches(_ text: String, _ environment: [String: String]) -> Bool { ChatLiveTestAccount.matches(URL(string: text)!, environment: environment) }
        XCTAssertTrue(matches("https://nas.example.test:5001/webapi", server))
        XCTAssertTrue(matches("https://nas.example.test", [ChatLiveTestAccount.serverKey: "https://nas.example.test:443"]))
        for other in ["https://nas.example.test", "https://nas.example.test:5000", "http://nas.example.test:5001", "https://nas.example.test.evil.test:5001"] {
            XCTAssertFalse(matches(other, server), other)
        }
        XCTAssertFalse(matches("https://nas.example.test:5001", [:]))
        XCTAssertFalse(matches("https://nas.example.test:5001", [ChatLiveTestAccount.serverKey: ""]))
        XCTAssertFalse(matches("http://nas.example.test", [ChatLiveTestAccount.serverKey: "http://nas.example.test"]))
        XCTAssertEqual(try ChatLiveTestAccount.username([ChatLiveTestAccount.usernameKey: " Sam "]), "Sam")
        XCTAssertThrowsError(try ChatLiveTestAccount.username([:]))
        XCTAssertThrowsError(try ChatLiveTestAccount.username([ChatLiveTestAccount.usernameKey: " "]))
    }
}
#endif
