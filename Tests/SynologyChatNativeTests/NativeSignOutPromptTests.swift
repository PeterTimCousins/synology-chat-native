import AppKit
import XCTest
@testable import SynologyChatNative

/// Every sign-in here is synthetic. The Keychain is replaced by a closure.
@MainActor final class NativeSignOutPromptTests: XCTestCase {
    private struct StorageFailure: Error {}

    private func connected(_ server: SessionTestServer) async throws -> NativeChatPreviewModel {
        let model = server.model()
        await server.connect(model)
        try await server.wait("live") { model.liveStatus == .live }
        model.selection = 23
        return model
    }

    func testDraftsAreConfirmedBeforeSigningOut() async throws {
        let server = SessionTestServer(), model = try await connected(server)
        defer { model.signOutLocally() }
        model.draft = "Not sent yet"
        var asked: [[String]] = [], removed: [String] = [], answer = NSApplication.ModalResponse.alertFirstButtonReturn
        func signOut() async {
            await NativeSignOutPrompt.signOut(model: model, removeSavedAccount: { removed.append($0.username) }) { alert in
                asked.append([alert.messageText] + alert.buttons.map(\.title))
                XCTAssertEqual(alert.buttons.map(\.keyEquivalent), ["\u{1b}", ""], "Escape keeps the sign-in and Return does nothing")
                return answer
            }
        }
        for keep in [NSApplication.ModalResponse.alertFirstButtonReturn, .abort] {
            answer = keep
            await signOut()
            XCTAssertTrue(model.connected); XCTAssertEqual(model.draft, "Not sent yet")
        }
        XCTAssertFalse(server.calls.contains("SYNO.API.Auth.logout")); XCTAssertTrue(removed.isEmpty)
        answer = .alertSecondButtonReturn
        await signOut()
        XCTAssertFalse(model.connected); XCTAssertTrue(model.drafts.isEmpty)
        XCTAssertEqual(removed, ["synthetic"])
        XCTAssertEqual(server.calls.filter { $0 == "SYNO.API.Auth.logout" }.count, 1)
        XCTAssertEqual(asked, Array(repeating: ["Sign out and remove your unsent drafts?", "Cancel", "Sign out"], count: 3))
    }

    func testSigningOutWithoutDraftsDoesNotAsk() async throws {
        let server = SessionTestServer(), model = try await connected(server)
        model.draft = "  \n"
        await NativeSignOutPrompt.signOut(model: model, removeSavedAccount: { _ in }) { _ in XCTFail("Nothing would be lost"); return .abort }
        XCTAssertFalse(model.connected)
    }

    func testEveryKindOfDraftCounts() async throws {
        let server = SessionTestServer(), model = try await connected(server)
        defer { model.signOutLocally() }
        XCTAssertFalse(model.hasUnsentDrafts)
        var poll = ChatPollDraft(); poll.choices[1].text = "Later"
        let schedule = ChatScheduleDraft(message: "Tomorrow")
        let kinds: [(String, () -> Void, () -> Void)] = [
            ("message", { model.drafts[24] = "Text" }, { model.drafts = [:] }),
            ("reply", { model.threadDrafts[7] = "Text" }, { model.threadDrafts = [:] }),
            ("poll", { model.pollDrafts[23] = poll }, { model.pollDrafts = [:] }),
            ("snippet", { model.snippetDrafts["23:0"] = .init(content: "let a = 1") }, { model.snippetDrafts = [:] }),
            ("scheduled draft", { model.retainScheduleDraft(schedule, channelID: 23, entry: .messageDraft) }, { model.scheduleDrafts = [:] }),
            ("new schedule", { model.retainScheduleDraft(schedule, channelID: 23, entry: .independent) }, { model.retainScheduleDraft(nil, channelID: 23, entry: .independent) }),
            ("open edit", { model.beginMessageEditing(owner: UUID()) }, { model.endMessageEditing(owner: model.activeMessageEditor!) })
        ]
        for (name, add, clear) in kinds {
            add(); XCTAssertTrue(model.hasUnsentDrafts, name)
            clear(); XCTAssertFalse(model.hasUnsentDrafts, name)
        }
        model.pollDrafts[23] = ChatPollDraft()
        XCTAssertFalse(model.hasUnsentDrafts, "An untouched form is not a draft")
    }

    func testUnreachableServerOffersToSignOutOnThisMac() async throws {
        let server = SessionTestServer(), model = try await connected(server)
        defer { model.signOutLocally() }
        model.draft = "Not sent yet"
        server.unreachable = true
        var asked: [String] = [], details: [String] = [], removed: [String] = [], failRemoval = false
        func signOut(_ answers: [NSApplication.ModalResponse]) async {
            var answers = answers
            await NativeSignOutPrompt.signOut(model: model, removeSavedAccount: {
                removed.append($0.username)
                if failRemoval { throw StorageFailure() }
            }) { alert in
                asked.append(alert.buttons.last!.title); details.append(alert.informativeText)
                return answers.removeFirst()
            }
            XCTAssertTrue(answers.isEmpty)
        }
        await signOut([.alertSecondButtonReturn, .alertFirstButtonReturn])
        XCTAssertTrue(model.connected); XCTAssertFalse(model.connecting)
        XCTAssertEqual(model.draft, "Not sent yet"); XCTAssertTrue(removed.isEmpty)
        XCTAssertEqual(model.error, "Could not confirm sign-out. You are still connected; try again when the server is available.")
        XCTAssertEqual(asked, ["Sign out", "Sign out on this Mac"])
        XCTAssertTrue(details[1].contains("stays valid until it expires"))

        failRemoval = true
        await signOut([.alertSecondButtonReturn, .alertSecondButtonReturn])
        XCTAssertFalse(model.connected); XCTAssertTrue(model.drafts.isEmpty)
        XCTAssertEqual(removed, ["synthetic"])
        XCTAssertEqual(model.visibleNotices.map(\.text), ["Signed out, but your session could not be removed from this Mac. Choose “Forget last session” in the sign-in window."])
    }

    func testDeniedSignOutIsNotOfferedLocallyAndAnOldAnswerCannotReachANewSignIn() async throws {
        let server = SessionTestServer(), model = try await connected(server)
        defer { model.signOutLocally() }
        server.refusal = 105
        await NativeSignOutPrompt.signOut(model: model, removeSavedAccount: { _ in XCTFail() }) { _ in XCTFail("The server answered"); return .abort }
        XCTAssertTrue(model.connected)
        server.refusal = nil
        model.draft = "Not sent yet"
        await NativeSignOutPrompt.signOut(model: model, removeSavedAccount: { _ in XCTFail() }) { _ in
            model.signOutLocally()
            return .alertSecondButtonReturn
        }
        XCTAssertFalse(server.calls.filter { $0 == "SYNO.API.Auth.logout" }.count > 1)
    }

    func testNothingCanBeTypedOrOpenedWhileSigningOut() async throws {
        let server = SessionTestServer(), model = try await connected(server)
        defer { model.signOutLocally() }
        var seen: [Bool] = []
        server.answers["SYNO.API.Auth.logout"] = { _ in
            seen.append(model.signingOut)
            XCTAssertFalse(model.canPresentQuickSwitcher)
            for command in NativeMenuCommand.allCases { XCTAssertFalse(model.canPerform(command), "\(command)") }
            return nil
        }
        XCTAssertTrue(model.canPerform(.search)); XCTAssertFalse(model.signingOut)
        server.unreachable = true
        let unconfirmed = await model.signOutNativeSession { _ in XCTFail() }
        XCTAssertEqual(unconfirmed, .unconfirmed); XCTAssertFalse(model.signingOut); XCTAssertTrue(model.canPerform(.search))
        server.unreachable = false; server.refusal = 105
        let denied = await model.signOutNativeSession { _ in XCTFail() }
        XCTAssertEqual(denied, .denied); XCTAssertFalse(model.signingOut); XCTAssertTrue(model.canPerform(.search))
        server.refusal = nil
        let done = await model.signOutNativeSession { _ in seen.append(model.signingOut) }
        XCTAssertEqual(done, .signedOut); XCTAssertFalse(model.signingOut)
        XCTAssertEqual(seen, [true, true])
    }
}
