import XCTest
@testable import SynologyChatNative

@MainActor final class NativeSavedSignInRestoreTests: XCTestCase {
    private var account:ChatAccount {
        .init(session:.init(baseURL:URL(string:"https://saved-sign-in.invalid")!,sid:"synthetic",synoToken:"synthetic"),
              username:"Synthetic",importedFromOfficialApp:false)
    }

    func testCancelHeldReadRejectsLateAccountWithoutConnecting() async throws {
        let restore = NativeSavedSignInRestore()
        let held = expectation(description:"Synthetic Keychain read held")
        var release:CheckedContinuation<ChatAccount?,Never>?
        var connections = 0
        let run = try XCTUnwrap(restore.start(load:{
            await withCheckedContinuation { release = $0;held.fulfill() }
        },onSignIn:{ _ in connections += 1 },onFailure:{ _ in XCTFail("Cancelled read must not show an error") }))
        await fulfillment(of:[held],timeout:1)
        XCTAssertTrue(restore.working)
        XCTAssertNil(restore.start(load:{ XCTFail("Duplicate read");return nil },onSignIn:{ _ in },onFailure:{ _ in }))
        restore.cancel()
        XCTAssertFalse(restore.working,"Cancel must stop the UI wait before macOS finishes")
        release?.resume(returning:account)
        await run.value
        XCTAssertEqual(connections,0)
        XCTAssertFalse(restore.working)
    }

    func testCancelBeforeReadStartsDoesNotQueueKeychainWork() async throws {
        let restore = NativeSavedSignInRestore()
        let run = try XCTUnwrap(restore.start(load:{ XCTFail("Retired read must not start");return nil },
            onSignIn:{ _ in XCTFail("No connection") },onFailure:{ _ in XCTFail("No failure") }))
        restore.cancel()
        await run.value
        XCTAssertFalse(restore.working)
    }

    func testOldReadFailureCannotClearReplacementAttemptOrPublishError() async throws {
        let restore = NativeSavedSignInRestore()
        let firstHeld = expectation(description:"First read held"),secondHeld = expectation(description:"Replacement held")
        var releaseFirst:CheckedContinuation<ChatAccount?,Error>?
        var releaseSecond:CheckedContinuation<ChatAccount?,Never>?
        var connections = 0
        let first = try XCTUnwrap(restore.start(load:{
            try await withCheckedThrowingContinuation { releaseFirst = $0;firstHeld.fulfill() }
        },onSignIn:{ _ in XCTFail("Old read must not connect") },onFailure:{ _ in XCTFail("Old error must not publish") }))
        await fulfillment(of:[firstHeld],timeout:1)
        restore.cancel()
        let second = try XCTUnwrap(restore.start(load:{
            await withCheckedContinuation { releaseSecond = $0;secondHeld.fulfill() }
        },onSignIn:{ _ in connections += 1 },onFailure:{ _ in XCTFail("Replacement should succeed") }))
        await fulfillment(of:[secondHeld],timeout:1)
        releaseFirst?.resume(throwing:ChatSignInError.storage)
        await first.value
        XCTAssertTrue(restore.working,"Late completion must not unlock a replacement's controls")
        releaseSecond?.resume(returning:account)
        await second.value
        XCTAssertEqual(connections,1)
        XCTAssertFalse(restore.working)
    }

    func testSuccessfulHandoffSurvivesSheetDisappearanceAndAsynchronousConnect() async throws {
        let restore = NativeSavedSignInRestore()
        let value = account
        var connected = false
        let run = try XCTUnwrap(restore.start(load:{ value },onSignIn:{ supplied in
            XCTAssertFalse(restore.working)
            restore.cancel() // Actual view's onDisappear after onSignIn dismisses it.
            await Task.yield()
            XCTAssertFalse(Task.isCancelled,"Sheet disposal must not cancel the successful connection task")
            XCTAssertEqual(supplied.session.sid,value.session.sid)
            connected = true
        },onFailure:{ _ in XCTFail("Unexpected failure") }))
        await run.value
        XCTAssertTrue(connected)
    }

    func testMissingAndUnreadableSavedAccountsReleaseControlsAndReportTypedFailure() async throws {
        let restore = NativeSavedSignInRestore()
        var failures:[NativeSavedSignInRestore.Failure] = []
        let missing = try XCTUnwrap(restore.start(load:{ nil },onSignIn:{ _ in XCTFail("Missing account") },onFailure:{ failures.append($0) }))
        await missing.value
        XCTAssertFalse(restore.working)
        let unreadable = try XCTUnwrap(restore.start(load:{ throw ChatSignInError.storage },onSignIn:{ _ in XCTFail("Unreadable account") },onFailure:{ failures.append($0) }))
        await unreadable.value
        XCTAssertFalse(restore.working)
        XCTAssertEqual(failures,[.missing,.unreadable])
    }
}
