import AppKit
import XCTest
@testable import SynologyChatNative

@MainActor final class NativeMessageEditExitPromptTests:XCTestCase {
    func testNoEditorAllowsCloseAndQuitWithoutPrompt() {
        for action in [NativeMessageEditExitPrompt.Action.closeWindow,.quit] {
            XCTAssertTrue(NativeMessageEditExitPrompt.confirm(isEditing:false,isSaving:false,action:action) { _ in
                XCTFail("Ordinary close/quit must remain unchanged");return .abort
            })
        }
    }
    func testOnlyExplicitDiscardAllowsUnsavedEditExit() {
        for action in [NativeMessageEditExitPrompt.Action.closeWindow,.quit] {
            for response in [NSApplication.ModalResponse.alertFirstButtonReturn,.alertSecondButtonReturn,.cancel,.abort] {
                let result = NativeMessageEditExitPrompt.confirm(isEditing:true,isSaving:false,action:action) { alert in
                    XCTAssertEqual(alert.buttons.count,2)
                    XCTAssertEqual(alert.buttons[0].title,"Keep Editing")
                    XCTAssertEqual(alert.buttons[0].keyEquivalent,"\r")
                    XCTAssertTrue(alert.buttons[1].hasDestructiveAction)
                    XCTAssertEqual(alert.buttons[1].keyEquivalent,"")
                    XCTAssertEqual(alert.buttons[1].title,action == .quit ? "Quit Without Saving" : "Close Without Saving")
                    return response
                }
                XCTAssertEqual(result,response == .alertSecondButtonReturn)
            }
        }
    }
    func testPendingSaveNeverOffersOrAcceptsDiscard() {
        for action in [NativeMessageEditExitPrompt.Action.closeWindow,.quit] {
            for response in [NSApplication.ModalResponse.alertFirstButtonReturn,.alertSecondButtonReturn,.cancel] {
                XCTAssertFalse(NativeMessageEditExitPrompt.confirm(isEditing:true,isSaving:true,action:action) { alert in
                    XCTAssertEqual(alert.buttons.map(\.title),["Keep Editing"])
                    XCTAssertTrue(alert.informativeText.contains("finish"))
                    return response
                })
            }
        }
    }
}
