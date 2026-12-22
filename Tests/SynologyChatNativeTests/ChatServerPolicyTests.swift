import XCTest
@testable import SynologyChatNative

final class ChatServerPolicyTests: XCTestCase {
    private func decode(_ json: String) throws -> ChatServerPolicy {
        try JSONDecoder().decode(ChatDisplaySettings.self, from: Data(json.utf8)).policy
    }

    func testPolicyReadsAdministratorChoices() throws {
        let policy = try decode(#"{"notify_type":"mention","allow_encryption":false,"notification_render_nickname":true,"allow_custom_jitsi":true,"allow_guest":false}"#)
        XCTAssertEqual(policy, .init(notifyType: "mention", allowEncryption: false, notificationUsesNickname: true,
                                     allowCustomJitsi: true, allowGuest: false))
        XCTAssertTrue(policy.encryptionDisabled)
    }

    func testMissingOrMalformedChoicesStayUnknownWithoutLosingTheRest() throws {
        XCTAssertEqual(try decode("{}"), .unknown)
        XCTAssertFalse(ChatServerPolicy.unknown.encryptionDisabled)
        let policy = try decode(#"{"notify_type":"later","allow_encryption":"false","allow_guest":true}"#)
        XCTAssertEqual(policy, .init(allowGuest: true))
    }

    func testServerReasonsExistInTheEnglishCatalogue() {
        for (code, reason) in ChatAPIError.serverReasons {
            let shown = ChatAPIError.server(code).message(language: .english)
            XCTAssertEqual(shown, reason)
            XCTAssertFalse(shown.contains(String(code)))
        }
    }
}
