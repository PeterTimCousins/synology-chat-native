import XCTest
@testable import SynologyChatNative

final class ChatConnectionAccountTests: XCTestCase {
    private func account(_ id: String, imported: Bool = false) -> ChatAccount {
        .init(session: .init(baseURL: URL(string: "https://synthetic.test")!, sid: id, synoToken: "synthetic"),
              username: id, importedFromOfficialApp: imported)
    }
    func testAConnectionNeedsTheAppsOwnSignIn() {
        let borrowed = account("borrowed", imported: true)
        for (supplied, current): (ChatAccount?, ChatAccount?) in [(nil, nil), (borrowed, nil), (nil, borrowed)] {
            XCTAssertThrowsError(try ChatConnectionAccount.select(supplied: supplied, current: current)) {
                guard case ChatSignInError.sessionRequired = $0 else { return XCTFail("\($0)") }
            }
        }
    }
    func testANewSignInReplacesTheCurrentAccount() throws {
        let signedIn = account("signed-in"), saved = account("saved")
        XCTAssertEqual(try ChatConnectionAccount.select(supplied: signedIn, current: saved).session.sid, "signed-in")
        XCTAssertEqual(try ChatConnectionAccount.select(supplied: nil, current: saved).session.sid, "saved")
    }
}
