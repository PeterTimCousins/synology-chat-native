import CryptoKit
import XCTest
@testable import SynologyChatNative

final class ChatReactionTableTests: XCTestCase {
    /// The checksum was taken from the earlier table, which was written as code.
    func testTheTableIsReadCompletely() {
        let lines = ChatReactionKind.allCases.map { "\($0.rawValue)|\($0.emoji)|\($0.category)|\($0.skinTone)|\($0.hasSkinTones)" }
        XCTAssertEqual(lines.count, 1784)
        XCTAssertEqual(SHA256.hash(data: Data(lines.joined(separator: "\n").utf8)).map { String(format: "%02x", $0) }.joined(),
                       "550832a0ed10c44ea34705b5a66d0231b20cf59bef2a436401784eb060d136a4")
    }
}
