#if DEBUG
import AppKit
import XCTest
@testable import SynologyChatNative

@MainActor final class NativeApplicationQuitTests:XCTestCase {
    private func editor(_ model:NativeChatPreviewModel,thread:Bool) async throws -> (ChatPost,UUID) {
        if thread { await model.openThread(try XCTUnwrap(model.posts.first { $0.id == 1003 })) }
        let post = try XCTUnwrap((thread ? model.replies : model.posts).first { $0.id == (thread ? 1102 : 1004) })
        let owner = UUID();model.beginMessageEditing(owner:owner,post:post)
        return (post,owner)
    }

    func testQuitPresentationSignalOccursOnlyAfterApprovalAndBeforeCleanup() async throws {
        var signals = 0
        let observer = NotificationCenter.default.addObserver(forName: NativeApplicationQuit.confirmedNotification, object: nil, queue: .main) { _ in signals += 1 }
        defer { NotificationCenter.default.removeObserver(observer) }
        XCTAssertFalse(NativeApplicationQuit.request(confirm: { false }, dismissPresentations: { XCTFail() }, terminate: { XCTFail() }))
        XCTAssertEqual(signals, 0)
        let terminated = expectation(description: "Approved quit")
        XCTAssertTrue(NativeApplicationQuit.request(confirm: { XCTAssertEqual(signals, 0); return true }, dismissPresentations: { XCTAssertEqual(signals, 1) }, terminate: { terminated.fulfill() }))
        await fulfillment(of: [terminated], timeout: 1)
        XCTAssertEqual(signals, 1)
    }

    func testKeepEditingPreservesMainAndThreadBeforeAnyPresentationCleanup() async throws {
        for thread in [false,true] {
            let model = try await NativeTimelineChecks.makeModel(actions:true)
            defer { model.signOutLocally() }
            let (_,owner) = try await editor(model,thread:thread)
            let session = model.messageEditorSession(owner:owner),root = model.threadRoot?.id,posts = model.posts.map(\.id)
            XCTAssertFalse(NativeApplicationQuit.request(confirm:{
                NativeMessageEditExitPrompt.confirmEditorExit(model:model,action:.quit) { _ in .alertFirstButtonReturn }
            },dismissPresentations:{ XCTFail("Keep Editing must not tear down any sheet") },terminate:{ XCTFail("Quit rejected") }))
            XCTAssertEqual(model.activeMessageEditor,owner)
            XCTAssertEqual(model.messageEditorSession(owner:owner),session)
            XCTAssertEqual(model.threadRoot?.id,root)
            XCTAssertEqual(model.posts.map(\.id),posts)
        }
    }

    func testAcceptedDiscardRetiresEditorBeforeSheetCleanupAndDoesNotPromptTwice() async throws {
        let model = try await NativeTimelineChecks.makeModel(actions:true)
        defer { model.signOutLocally() }
        _ = try await editor(model,thread:true)
        var alerts = 0,events:[String] = []
        let terminated = expectation(description:"Deferred termination")
        XCTAssertTrue(NativeApplicationQuit.request(confirm:{
            NativeMessageEditExitPrompt.confirmEditorExit(model:model,action:.quit) { _ in
                XCTAssertNotNil(model.threadRoot,"Review must happen before retiring the thread binding")
                alerts += 1;events.append("review");return .alertSecondButtonReturn
            }
        },dismissPresentations:{
            XCTAssertFalse(model.isEditingMessage)
            XCTAssertNil(model.threadRoot,"Accepted quit must prevent the thread sheet reattaching")
            events.append("dismiss")
        },terminate:{
            XCTAssertTrue(NativeMessageEditExitPrompt.confirmEditorExit(model:model,action:.quit) { _ in
                XCTFail("applicationShouldTerminate must not ask for the discarded editor again");return .abort
            })
            events.append("terminate");terminated.fulfill()
        }))
        await fulfillment(of:[terminated],timeout:1)
        XCTAssertEqual(alerts,1)
        XCTAssertEqual(events,["review","dismiss","terminate"])
    }

    func testQuitDuringAnUploadAsksOnceAndClosingTheWindowDoesNotAsk() async throws {
        let model = try await NativeTimelineChecks.makeModel(actions:true)
        defer { model.uploading = false;model.signOutLocally() }
        var asked:[String] = [],answer = NSApplication.ModalResponse.alertFirstButtonReturn
        func confirm(_ action:NativeMessageEditExitPrompt.Action)->Bool {
            NativeMessageEditExitPrompt.confirmEditorExit(model:model,action:action) { alert in
                asked.append(alert.messageText);XCTAssertEqual(alert.buttons.map(\.title),["Keep Uploading","Quit Anyway"]);return answer
            }
        }
        XCTAssertTrue(confirm(.quit));XCTAssertTrue(asked.isEmpty)
        model.uploading = true
        XCTAssertTrue(confirm(.closeWindow));XCTAssertTrue(asked.isEmpty,"Uploads continue after the window closes")
        XCTAssertFalse(confirm(.quit));XCTAssertTrue(model.uploading)
        answer = .abort;XCTAssertFalse(confirm(.quit))
        answer = .alertSecondButtonReturn;XCTAssertTrue(confirm(.quit));XCTAssertEqual(asked.count,3)
        XCTAssertTrue(confirm(.quit));XCTAssertEqual(asked.count,3,"AppKit reviews the same quit again")
        model.uploading = false;model.uploading = true;answer = .alertFirstButtonReturn
        XCTAssertFalse(confirm(.quit));XCTAssertEqual(asked.count,4,"A new upload needs its own approval")
    }

    func testPendingRealSyntheticSavePreventsQuitAndSheetDismissal() async throws {
        let model = try await NativeTimelineChecks.makeModel(actions:true)
        defer { NativeTimelineChecks.releaseHeldActionSet();model.signOutLocally() }
        let (post,owner) = try await editor(model,thread:true)
        let session = try XCTUnwrap(model.messageEditorSession(owner:owner))
        NativeTimelineChecks.holdNextActionSet()
        let save = Task { await model.edit(post,text:"Pending synthetic quit test",owner:owner,session:session) }
        for _ in 0..<100 {
            if NativeTimelineChecks.safeActionSnapshot()["holding_set"] as? Bool == true { break }
            try await Task.sleep(nanoseconds:10_000_000)
        }
        XCTAssertEqual(NativeTimelineChecks.safeActionSnapshot()["holding_set"] as? Bool,true)
        XCTAssertTrue(model.isSavingMessageEdit)
        XCTAssertFalse(NativeApplicationQuit.request(confirm:{
            NativeMessageEditExitPrompt.confirmEditorExit(model:model,action:.quit) { alert in
                XCTAssertEqual(alert.buttons.map(\.title),["Keep Editing"])
                return .alertSecondButtonReturn // No injected response may bypass a pending save.
            }
        },dismissPresentations:{ XCTFail("Saving thread must stay attached") },terminate:{ XCTFail("Saving quit rejected") }))
        XCTAssertEqual(model.activeMessageEditor,owner)
        XCTAssertEqual(model.threadRoot?.id,1003)
        NativeTimelineChecks.releaseHeldActionSet()
        let saved = await save.value
        XCTAssertTrue(saved)
    }

    func testDiscardCannotRetireReplacementSessionCreatedDuringModalReview() async throws {
        let model = try await NativeTimelineChecks.makeModel(actions:true)
        defer { model.signOutLocally() }
        let (post,owner) = try await editor(model,thread:true)
        let before = model.messageEditorSession(owner:owner)
        XCTAssertFalse(NativeMessageEditExitPrompt.confirmEditorExit(model:model,action:.quit) { _ in
            model.beginMessageEditing(owner:owner,post:post)
            return .alertSecondButtonReturn
        })
        XCTAssertEqual(model.activeMessageEditor,owner)
        XCTAssertNotEqual(model.messageEditorSession(owner:owner),before)
        XCTAssertEqual(model.threadRoot?.id,1003)
    }
}
#endif
