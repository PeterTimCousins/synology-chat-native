import XCTest
@testable import SynologyChatNative

@MainActor final class NativeSessionRestoreTests: XCTestCase {
    private let server = SessionTestServer()
    private var delays: [TimeInterval] = []
    private var loads = 0
    private var watches = 0
    private var stops = 0
    private var networkAvailable: (@MainActor () -> Void)?
    /// Runs in place of each delay. Without it, a wait lasts until something ends it.
    private var onDelay: ((Int) -> Void)?

    private func model() -> NativeChatPreviewModel {
        let restore = NativeSessionRestore(watchNetwork: { available in
            self.watches += 1; self.networkAvailable = available
            return { MainActor.assumeIsolated { self.stops += 1 } }
        }, sleep: { delay in
            self.delays.append(delay)
            if let onDelay = self.onDelay { onDelay(self.delays.count) }
            else { try await Task.sleep(nanoseconds: 3_600_000_000_000) }
        })
        let model = server.model(sessionRestore: restore)
        addTeardownBlock { @MainActor in model.signOutLocally(); self.networkAvailable = nil; self.onDelay = nil }
        return model
    }
    private func restore(_ model: NativeChatPreviewModel) async -> NativeConnectOutcome {
        await model.restoreSessionWhenReachable { self.loads += 1; return SessionTestServer.account() }
    }

    private func resume(_ model: NativeChatPreviewModel) async -> NativeConnectOutcome {
        await model.resumeWaitingForServer { self.loads += 1; return SessionTestServer.account() }
    }

    func testAnUnreachableServerIsTriedAgainWithGrowingDelays() async throws {
        server.unreachable = true
        let model = model()
        onDelay = { count in
            XCTAssertTrue(model.waitingForServer)
            XCTAssertNil(model.error)
            XCTAssertEqual(model.waitingReason, ChatAPIError.connection.message(), "The reason stays visible while waiting")
            if count == 10 { self.server.unreachable = false }
        }
        let outcome = await restore(model)
        XCTAssertEqual(outcome, .connected)
        XCTAssertTrue(model.connected)
        XCTAssertFalse(model.waitingForServer)
        XCTAssertNil(model.waitingReason)
        XCTAssertEqual(delays, [2, 4, 8, 16, 32, 64, 128, 256, 300, 300])
        XCTAssertEqual(loads, 1, "Waiting must not ask for Keychain access again")
        XCTAssertEqual([watches, stops], [1, 1])
    }

    func testANetworkThatReturnsEndsTheWaitForEveryCaller() async throws {
        server.unreachable = true
        let model = model()
        async let hidden = restore(model)
        try await server.wait("waiting") { model.waitingForServer && self.delays == [2] }
        async let window = restore(model)
        networkAvailable?()
        try await server.wait("second failure") { self.delays == [2, 2] }
        server.unreachable = false
        networkAvailable?()
        let outcomes = await [hidden, window]
        XCTAssertEqual(outcomes, [.connected, .connected])
        XCTAssertEqual(loads, 1)
        XCTAssertEqual(server.calls.filter { $0 == "SYNO.Chat.User.list" }.count, 1, "Both callers share one attempt")
    }

    func testOnlyAnUnreachableServerIsTriedAgain() async throws {
        let model = model()
        server.refusal = 119
        let rejected = await restore(model)
        XCTAssertEqual(rejected, .failed)
        XCTAssertNotNil(model.error)
        let missing = await model.restoreSessionWhenReachable { nil }
        XCTAssertEqual(missing, .noSavedAccount)
        let unreadable = await model.restoreSessionWhenReachable { throw ChatSignInError.storage }
        XCTAssertEqual(unreadable, .failed)
        XCTAssertFalse(model.waitingForServer)
        XCTAssertEqual(watches, 0); XCTAssertTrue(delays.isEmpty)

        for error in [ChatAPIError.connection, ChatAPIError.http(503), ChatSignInError.connection, ChatQuickConnectError.discovery] as [Error] {
            XCTAssertEqual(NativeConnectOutcome.failure(error), .unreachable, "\(error)")
        }
        for error in [ChatAPIError.http(403), ChatAPIError.server(105), ChatAPIError.server(119), ChatSignInError.storage] as [Error] {
            XCTAssertEqual(NativeConnectOutcome.failure(error), .failed, "\(error)")
        }
        for error in [ChatAPIError.chatNotInstalled, ChatAPIError.invalidResponse, ChatAPIError.server(414), ChatAPIError.server(416), ChatAPIError.server(603)] {
            XCTAssertEqual(NativeConnectOutcome.failure(error), .starting, "\(error)")
        }
    }

    func testAServerThatIsStillStartingGetsMoreTime() async throws {
        server.unreachable = true
        let model = model()
        onDelay = { count in
            XCTAssertTrue(model.waitingForServer)
            if count == 2 { self.server.unreachable = false; self.server.refusal = 414 }
            if count == 4 { XCTAssertEqual(model.waitingReason, ChatAPIError.server(414).message()); self.server.refusal = nil }
        }
        let outcome = await restore(model)
        XCTAssertEqual(outcome, .connected)
        XCTAssertEqual(delays, [2, 4, 30, 30])
    }

    func testAServerThatNeverFinishesStartingEndsTheWaitWithItsReason() async throws {
        server.refusal = 414
        let model = model()
        let direct = await restore(model)
        XCTAssertEqual(direct, .failed, "A server that was reached at once reports its problem")
        XCTAssertTrue(delays.isEmpty)

        server.unreachable = true
        onDelay = { count in if count == 1 { self.server.unreachable = false } }
        let outcome = await restore(model)
        XCTAssertEqual(outcome, .failed)
        XCTAssertEqual(delays, [2] + Array(repeating: 30, count: 20))
        XCTAssertFalse(model.waitingForServer)
        XCTAssertEqual(model.error, ChatAPIError.server(414).message())
    }

    func testAnExpiredSessionEndsTheWaitAtOnce() async throws {
        server.unreachable = true
        let model = model()
        onDelay = { _ in self.server.unreachable = false; self.server.refusal = 119 }
        let outcome = await restore(model)
        XCTAssertEqual(outcome, .failed)
        XCTAssertEqual(delays, [2])
        XCTAssertNotNil(model.error)
    }

    func testClosingTheSignInWindowResumesTheWaitWithTheAccountSavedNow() async throws {
        server.unreachable = true
        let model = model()
        XCTAssertFalse(model.stopWaitingForServer(), "There was no wait to interrupt")
        async let first = restore(model)
        try await server.wait("waiting") { model.waitingForServer && !self.delays.isEmpty }
        networkAvailable?()
        for _ in 0..<100_000 where !model.connecting { await Task.yield() }
        XCTAssertTrue(model.stopWaitingForServer(), "The interrupted attempt is still finishing")
        async let resumed = resume(model)
        let ended = await first
        XCTAssertEqual(ended, .superseded)
        try await server.wait("waiting again") { model.waitingForServer }
        XCTAssertEqual(loads, 2)
        server.unreachable = false
        networkAvailable?()
        let outcome = await resumed
        XCTAssertEqual(outcome, .connected)

        model.signOutLocally()
        let removed = await model.resumeWaitingForServer { nil }
        XCTAssertEqual(removed, .noSavedAccount)
        XCTAssertFalse(model.connected)
    }

    func testAKeptSignInWaitsForTheServerButATemporaryOneDoesNot() async throws {
        server.unreachable = true
        let model = model()
        // The wait continues from the Keychain after the sign-in window closes, so only a sign-in saved there may start one.
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        for storage in [ChatAccount.SessionStorage.memory, .privateFile(file)] {
            var temporary = SessionTestServer.account()
            temporary.sessionStorage = storage
            await model.signIn(using: temporary, warning: nil)
            try await server.settle()
            XCTAssertFalse(model.waitingForServer)
            XCTAssertNotNil(model.error)
        }

        var kept = SessionTestServer.account()
        kept.sessionStorage = .keychain
        await model.signIn(using: kept, warning: nil)
        try await server.wait("waiting") { model.waitingForServer && !self.delays.isEmpty }
        server.unreachable = false
        networkAvailable?()
        try await server.wait("connected") { model.connected }
    }

    func testSigningInByHandEndsTheWait() async throws {
        server.unreachable = true
        let model = model()
        async let waiting = restore(model)
        try await server.wait("waiting") { model.waitingForServer && !self.delays.isEmpty }
        server.unreachable = false
        await server.connect(model)
        XCTAssertTrue(model.connected)
        XCTAssertFalse(model.waitingForServer)
        let outcome = await waiting
        XCTAssertEqual(outcome, .superseded)
        networkAvailable?()
        try await server.settle()
        XCTAssertEqual(server.calls.filter { $0 == "SYNO.Chat.User.list" }.count, 2, "One sign-in and its refresh after going live")
        XCTAssertEqual(stops, 1)
    }

    func testOpeningSignInDuringAnAttemptLeavesTheNextSignInFree() async throws {
        server.unreachable = true
        let model = model()
        async let waiting = restore(model)
        try await server.wait("waiting") { model.waitingForServer && !self.delays.isEmpty }
        server.unreachable = false
        networkAvailable?()
        for _ in 0..<100_000 where !model.connecting { await Task.yield() }
        XCTAssertTrue(model.connecting)
        model.stopWaitingForServer()
        XCTAssertFalse(model.connecting); XCTAssertFalse(model.waitingForServer)
        let outcome = await waiting
        XCTAssertEqual(outcome, .superseded)
        XCTAssertFalse(model.connected, "The ended attempt has no authority to connect")
        await server.connect(model)
        XCTAssertTrue(model.connected)
    }

    func testSigningOutEndsTheWait() async throws {
        server.unreachable = true
        let model = model()
        async let waiting = restore(model)
        try await server.wait("waiting") { model.waitingForServer && !self.delays.isEmpty }
        model.signOutLocally()
        let outcome = await waiting
        XCTAssertEqual(outcome, .superseded)
        XCTAssertFalse(model.waitingForServer)
        XCTAssertEqual(delays, [2])
    }
}
