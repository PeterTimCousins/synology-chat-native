import AppKit
import SwiftUI
import XCTest
@testable import SynologyChatNative

/// What reaches the server from a composer, and what happens to the draft when
/// the server refuses it. All requests stay in this process.
@MainActor final class ChatMessageSendingTests: XCTestCase {
    private let account = ChatAccount(session: .init(baseURL: URL(string: "https://sending.invalid")!, sid: "synthetic", synoToken: "synthetic"),
                                      username: "synthetic", importedFromOfficialApp: false)
    private func model(draftStore: NativeDraftStore? = nil, encryption: ChatEncryptionSession? = nil) async throws -> NativeChatPreviewModel {
        SendingProtocol.reset()
        let model = NativeChatPreviewModel(restoreNotificationPreference: false, encryption: encryption, makeClient: { session in
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [SendingProtocol.self]
            return try ChatAPIClient(session: session, network: URLSession(configuration: config),
                                     makeAttachmentNetwork: { URLSession(configuration: config) })
        }, makeLiveConnection: { session, version in
            ChatLiveConnection(session: session, version: version, makeSocket: { _ in SendingSocket() })
        }, draftStore: draftStore, notificationDefaults: nil)
        await model.connect(using: account)
        for _ in 0..<200 where model.liveStatus != .live { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(model.liveStatus, .live)
        model.selection = 93
        model.loadSelection()
        await model.historyTask?.value
        addTeardownBlock { @MainActor in model.signOutLocally(); SendingProtocol.reset() }
        return model
    }

    func testOutgoingTextDropsOuterWhitespaceButKeepsCodeIndentation() {
        XCTAssertEqual(ChatMessageText.outgoing("\n  Hello\n\nthere \n\n"), "Hello\n\nthere")
        XCTAssertEqual(ChatMessageText.outgoing("\n```\n    indented\n\n```\n"), "```\n    indented\n\n```")
        XCTAssertEqual(ChatMessageText.outgoing("```    first\nsecond"), "```    first\nsecond")
        XCTAssertEqual(ChatMessageText.outgoing(" \n\t "), "")
    }

    func testMessagesAndRepliesAreTrimmedOnTheWireAndClearTheirExactDraft() async throws {
        let model = try await model()
        let root = try XCTUnwrap(model.posts.first)
        await model.openThread(root)
        for reply in [false, true] {
            let draft = "\n\n  Caf\u{e9} 🟣\n\n"
            if reply { model.replyDraft = draft } else { model.draft = draft }
            if reply { await model.sendReply() } else { await model.send() }
            XCTAssertEqual(SendingProtocol.messages.last, "Caf\u{e9} 🟣")
            XCTAssertEqual(reply ? model.replyDraft : model.draft, "")
        }
        XCTAssertEqual(SendingProtocol.messages.count, 2)
    }

    func testRefusalsKeepTheDraftAndSayWhyInsteadOfClaimingUncertainDelivery() async throws {
        let model = try await model()
        let root = try XCTUnwrap(model.posts.first)
        await model.openThread(root)
        for code in [403, 410, 411, 416, 119, 999] {
            for reply in [false, true] {
                SendingProtocol.refusal = code
                if reply { model.replyDraft = "Keep me \n" } else { model.draft = "Keep me \n" }
                let before = SendingProtocol.messages.count
                if reply { await model.sendReply() } else { await model.send() }
                XCTAssertEqual(SendingProtocol.messages.count, before + 1, "Never repeated")
                XCTAssertEqual(reply ? model.replyDraft : model.draft, "Keep me \n")
                XCTAssertFalse(model.needsDeliveryCheck)
                XCTAssertFalse(model.sending)
                XCTAssertEqual(model.error, ChatAPIError.server(code).message() + " Your draft is kept.")
            }
        }
    }

    func testGenericServerFailureAndLostRepliesStayUnconfirmed() async throws {
        let model = try await model()
        await model.openThread(try XCTUnwrap(model.posts.first))
        for code in [117, 0] {
            SendingProtocol.refusal = code
            model.draft = "Keep me"; model.replyDraft = "Keep me"
            await model.send()
            XCTAssertTrue(model.needsDeliveryCheck)
            XCTAssertEqual(model.draft, "Keep me")
            XCTAssertTrue(model.error?.contains("could not be confirmed") == true)
            await model.sendReply()
            XCTAssertEqual(model.replyDraft, "Keep me")
            XCTAssertTrue(model.error?.contains("could not be confirmed") == true)
        }
    }

    func testRefusedStickerSaysWhy() async throws {
        let model = try await model()
        await model.stickers.load()
        for (code, uncertain) in [(403, false), (117, true)] {
            SendingProtocol.refusal = code
            model.draft = "An unrelated draft"
            let destination = try XCTUnwrap(model.stickerDestination(inThread: false))
            await model.sendSticker("dog_01", to: destination)
            XCTAssertFalse(model.needsDeliveryCheck, "A sticker leaves no draft to check")
            XCTAssertEqual(model.error == ChatAPIError.server(403).message(), !uncertain)
        }
    }

    private func wait(_ what: String, _ condition: () -> Bool) async throws {
        for _ in 0..<300 { if condition() { return }; try await Task.sleep(nanoseconds: 10_000_000) }
        XCTFail("Timed out: " + what)
    }
    private func saved(_ store: NativeDraftStore) throws -> [NativeDraftStore.Entry] {
        let scope = try XCTUnwrap(ChatNotificationAccountScope.make(account: account, userID: 10))
        return try store.activate(scope: scope)
    }

    private func post(_ id: Int, _ text: String, thread: Int = 0, creator: Int = 10, sent: Date = Date()) throws -> ChatPost {
        try JSONDecoder().decode(ChatPost.self, from: JSONSerialization.data(withJSONObject: [
            "post_id": id, "channel_id": 93, "creator_id": creator, "type": "normal", "message": text, "thread_id": thread,
            "create_at": sent.timeIntervalSince1970 * 1000] as [String: Any]))
    }

    func testAnUnconfirmedMessageIsRememberedOnlyWhereItWasWritten() async throws {
        let model = try await model()
        await model.openThread(try XCTUnwrap(model.posts.first))
        model.draft = "in the channel"; model.replyDraft = "in the thread"
        SendingProtocol.refusal = 0
        await model.sendReply()
        XCTAssertTrue(model.replyNeedsDeliveryCheck)
        XCTAssertFalse(model.needsDeliveryCheck, "The conversation's own draft was never sent")
        await model.send()
        XCTAssertTrue(model.needsDeliveryCheck)
        // Another conversation has nothing to check, and sending there does not settle this one.
        SendingProtocol.refusal = nil
        model.selection = 94
        XCTAssertFalse(model.needsDeliveryCheck)
        model.draft = "elsewhere"
        await model.send()
        XCTAssertEqual(model.draft, "")
        model.selection = 93
        XCTAssertTrue(model.needsDeliveryCheck)
        XCTAssertEqual(model.draft, "in the channel")
        // Sending it again is the user's decision, and settles only this composer.
        await model.send()
        XCTAssertEqual(model.draft, "")
        XCTAssertFalse(model.needsDeliveryCheck)
        XCTAssertNotNil(model.deliveryChecks.attempts[.init(channelID: 93, rootID: 100)])
        await model.openThread(try XCTUnwrap(model.posts.first { $0.id == 100 }))
        XCTAssertEqual(model.replyDraft, "in the thread")
        XCTAssertTrue(model.replyNeedsDeliveryCheck)
        model.replyDraft = "in the thread, with more"
        XCTAssertTrue(model.replyNeedsDeliveryCheck, "Editing the text does not answer the question")
        model.replyDraft = ""
        XCTAssertFalse(model.replyNeedsDeliveryCheck)
        model.replyDraft = "something else"
        XCTAssertFalse(model.replyNeedsDeliveryCheck)
    }

    func testReturnedTextInFrontOfNewerTextIsNotSentAgainWithTheNextReturn() async throws {
        let model = try await model(), warning = "The start of this text may already have been sent. Check the conversation. Send again to send all of it."
        await model.openThread(try XCTUnwrap(model.posts.first))
        func text(_ thread: Bool) -> String { thread ? model.replyDraft : model.draft }
        func write(_ value: String, _ thread: Bool) { if thread { model.replyDraft = value } else { model.draft = value } }
        func submit(_ thread: Bool) async throws {
            model.submitMessage(inThread: thread)
            try await wait("finished") { !model.sending }
        }
        for thread in [false, true] {
            SendingProtocol.messages = []; SendingProtocol.refusal = 0; SendingProtocol.holds = true
            write("A", thread); model.submitMessage(inThread: thread)
            try await wait("dispatched") { SendingProtocol.messages.count == 1 }
            write("B", thread)
            SendingProtocol.release(); SendingProtocol.holds = false
            try await wait("returned") { text(thread) == "A\nB" && !model.sending }
            SendingProtocol.refusal = nil
            // The Return that was meant for B alone.
            try await submit(thread)
            XCTAssertEqual(SendingProtocol.messages, ["A"]); XCTAssertEqual(text(thread), "A\nB")
            XCTAssertEqual(model.error, warning)
            // Sending once more is a choice.
            try await submit(thread)
            XCTAssertEqual(SendingProtocol.messages, ["A", "A\nB"]); XCTAssertEqual(text(thread), ""); XCTAssertNil(model.error)

            // Unchanged text, and text without the returned part, need no second press.
            for next in ["C", "newer"] {
                SendingProtocol.messages = []; SendingProtocol.refusal = 0
                write("C", thread); try await submit(thread)
                XCTAssertEqual(text(thread), "C")
                SendingProtocol.refusal = nil
                write(next, thread); try await submit(thread)
                XCTAssertEqual(SendingProtocol.messages, ["C", next])
            }
        }
    }

    func testReconnectingDuringASendAsksBeforeSendingItAgainWithNewerText() async throws {
        let model = try await model()
        SendingProtocol.holds = true
        model.draft = "A"; model.submitMessage()
        try await wait("dispatched") { SendingProtocol.messages.count == 1 }
        model.draft = "B"
        await model.connect(using: account)
        SendingProtocol.release(); SendingProtocol.holds = false
        try await wait("live") { model.liveStatus == .live }
        model.selection = 93; model.loadSelection(); await model.historyTask?.value
        XCTAssertEqual(model.draft, "A\nB")
        model.submitMessage()
        XCTAssertEqual(model.draft, "A\nB"); XCTAssertFalse(model.sending)
        XCTAssertEqual(SendingProtocol.messages, ["A"])
        await model.send()
        XCTAssertEqual(SendingProtocol.messages, ["A", "A\nB"])
    }

    func testAnUnconfirmedReplySurvivesAReconnectAndEndsWithTheAccount() async throws {
        let model = try await model()
        await model.openThread(try XCTUnwrap(model.posts.first))
        SendingProtocol.holds = true
        model.replyDraft = "on its way"; model.submitMessage(inThread: true)
        try await wait("dispatched") { SendingProtocol.messages.count == 1 }
        await model.connect(using: account)
        SendingProtocol.release()
        SendingProtocol.holds = false
        try await wait("live") { model.liveStatus == .live }
        model.selection = 93
        model.loadSelection()
        await model.historyTask?.value
        await model.openThread(try XCTUnwrap(model.posts.first))
        XCTAssertEqual(model.replyDraft, "on its way")
        XCTAssertTrue(model.replyNeedsDeliveryCheck)
        XCTAssertFalse(model.needsDeliveryCheck)
        XCTAssertEqual(SendingProtocol.messages, ["on its way"], "Never repeated")
        model.signOutLocally()
        XCTAssertTrue(model.deliveryChecks.attempts.isEmpty)
    }

    func testAMessageThatTurnsOutToHaveArrivedLeavesTheComposer() async throws {
        let model = try await model()
        SendingProtocol.refusal = 0
        model.draft = "did it arrive?\n"
        await model.send()
        XCTAssertTrue(model.needsDeliveryCheck)
        // The same words from before, from someone else, in a thread, or numbered below what was already loaded.
        let root = try XCTUnwrap(model.posts.first)
        for other in [try post(302, "did it arrive?", creator: 11),
                      try post(303, "did it arrive?", thread: 100), try post(99, "did it arrive?"), try post(304, "did it arrive??")] {
            model.posts = [root, other]
            XCTAssertTrue(model.needsDeliveryCheck, "\(other.id)")
        }
        model.posts = [root, try post(305, "did it arrive?")]
        XCTAssertFalse(model.needsDeliveryCheck)
        XCTAssertEqual(model.draft, "")
        XCTAssertNil(model.error)

        // Text added since then is kept, with the warning.
        model.draft = "second"
        await model.send()
        model.draft = "second, and more"
        model.posts.append(try post(306, "second"))
        XCTAssertEqual(model.draft, "second, and more")
        XCTAssertTrue(model.needsDeliveryCheck)
    }

    func testMessagesWrittenDuringASendGoOutOnceEachAndInOrder() async throws {
        let model = try await model()
        await model.openThread(try XCTUnwrap(model.posts.first))
        for reply in [false, true] {
            SendingProtocol.messages = []; SendingProtocol.threads = []; SendingProtocol.holds = true
            func write(_ text: String) { if reply { model.replyDraft += text } else { model.draft += text } }
            func draft() -> String { reply ? model.replyDraft : model.draft }
            for text in ["hello", "how are you", "hello"] {
                write(text)
                model.submitMessage(inThread: reply)
                XCTAssertEqual(draft(), "", "The composer is free before the server answers")
            }
            write("still typing")
            for count in 1...3 {
                try await wait("message \(count)") { SendingProtocol.messages.count == count }
                XCTAssertTrue(model.sending)
                SendingProtocol.release()
            }
            try await wait("finished") { !model.sending }
            XCTAssertEqual(SendingProtocol.messages, ["hello", "how are you", "hello"])
            XCTAssertEqual(SendingProtocol.threads, Array(repeating: reply ? "100" : "0", count: 3))
            XCTAssertEqual(draft(), "still typing")
            XCTAssertNil(model.error)
            XCTAssertTrue(model.pendingMessages.isEmpty)
        }
    }

    func testAFailedSendReturnsEveryWaitingMessageToWhereItWasWritten() async throws {
        for (code, uncertain) in [(403, false), (117, true), (0, true)] {
            let model = try await model()
            await model.openThread(try XCTUnwrap(model.posts.first))
            SendingProtocol.holds = true
            model.draft = "first"; model.submitMessage()
            model.draft = "second"; model.submitMessage()
            model.replyDraft = "a reply"; model.submitMessage(inThread: true)
            model.draft = "third, unfinished"
            model.selection = 94
            model.draft = "elsewhere"; model.submitMessage()
            XCTAssertEqual(model.draft, "")
            try await wait("dispatched") { SendingProtocol.messages.count == 1 }
            SendingProtocol.refusal = code
            SendingProtocol.release()
            try await wait("failed") { !model.sending }
            try await Task.sleep(nanoseconds: 100_000_000)
            XCTAssertEqual(SendingProtocol.messages, ["first"], "Nothing follows a failed message by itself")
            XCTAssertEqual(model.drafts[93], "first\nsecond\nthird, unfinished")
            XCTAssertEqual(model.threadDrafts[100], "a reply")
            XCTAssertEqual(model.drafts[94], "elsewhere")
            XCTAssertFalse(model.needsDeliveryCheck, "The open conversation was never tried")
            XCTAssertFalse(model.replyNeedsDeliveryCheck)
            model.selection = 93
            XCTAssertEqual(model.needsDeliveryCheck, uncertain)
            XCTAssertTrue(model.error?.contains("Your draft is kept.") == true)
            XCTAssertTrue(model.pendingMessages.isEmpty)
            model.signOutLocally()
        }
    }

    func testAWaitingMessageStaysInItsConversationWhenThatClosesOrTheConnectionDrops() async throws {
        for closes in [false, true] {
            let model = try await model()
            SendingProtocol.holds = true
            model.draft = "first"; model.submitMessage()
            model.selection = 94
            model.draft = "second"; model.submitMessage()
            try await wait("dispatched") { SendingProtocol.messages.count == 1 }
            if closes { model.channels.removeAll { $0.id == 94 } } else { model.liveStatus = .reconnecting }
            SendingProtocol.release()
            try await wait("finished") { !model.sending }
            XCTAssertEqual(SendingProtocol.messages, ["first"])
            XCTAssertEqual(model.drafts, [93: "", 94: "second"])
            XCTAssertEqual(model.error, "Your message was not sent. Your draft is kept.")
            XCTAssertFalse(model.needsDeliveryCheck)
            model.signOutLocally()
        }
    }

    func testFastTypingInTheOpenConversationSendsEachMessageAndKeepsTheInsertionPoint() async throws {
        let model = try await model()
        let defaults = ComposerTestDefaults()
        defaults.set(true, forKey: NativeDesktopPreferences.returnSendsKey)
        let host = NSHostingView(rootView: AnyView(NativeChatPreviewView(model: model, appearancePreferences: .init(defaults: nil)).defaultAppStorage(defaults)))
        let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 900, height: 640), styleMask: [], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host
        defer { host.rootView = AnyView(EmptyView()); window.contentView = nil; window.close() }
        func editor(_ view: NSView) -> NativeComposerText.ComposerTextView? {
            (view as? NativeComposerText.ComposerTextView) ?? view.subviews.lazy.compactMap(editor).first
        }
        func settle() async throws { for _ in 0..<10 { try await Task.sleep(nanoseconds: 15_000_000); host.layoutSubtreeIfNeeded() } }
        try await settle()
        let composer = try XCTUnwrap(editor(host))
        XCTAssertTrue(window.makeFirstResponder(composer))
        func type(_ text: String) {
            for character in text {
                let key = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
                    characters: String(character), charactersIgnoringModifiers: String(character), isARepeat: false, keyCode: character == "\r" ? 36 : 4)!
                composer.keyDown(with: key)
            }
        }
        SendingProtocol.holds = true
        type("hello\rhow are you\rfine")
        XCTAssertEqual(model.draft, "fine")
        try await wait("first") { SendingProtocol.messages.count == 1 }
        SendingProtocol.release()
        try await wait("second") { SendingProtocol.messages.count == 2 }
        try await settle()
        XCTAssertEqual(composer.string, "fine")
        SendingProtocol.refusal = 403
        SendingProtocol.release()
        try await wait("refused") { !model.sending }
        try await settle()
        type("!")
        XCTAssertEqual(SendingProtocol.messages, ["hello", "how are you"])
        XCTAssertEqual(model.draft, "how are you\nfine!")
        XCTAssertEqual(composer.string, "how are you\nfine!")
    }

    func testACommandWaitsInTheComposerWhileAMessageIsOnItsWay() async throws {
        let model = try await model()
        SendingProtocol.holds = true
        model.draft = "first"; model.submitMessage()
        model.draft = "/help"
        XCTAssertFalse(model.canSend)
        model.submitMessage()
        XCTAssertEqual(model.draft, "/help")
        try await wait("dispatched") { SendingProtocol.messages.count == 1 }
        SendingProtocol.release()
        try await wait("finished") { !model.sending }
        XCTAssertEqual(SendingProtocol.messages, ["first"])
        XCTAssertTrue(model.canSend)
    }

    func testAMessageOnItsWayIsRecoveredUntilTheServerConfirmsIt() async throws {
        let store = NativeDraftStore(), model = try await model(draftStore: store)
        SendingProtocol.holds = true
        model.draft = "on its way"; model.submitMessage()
        model.draft = "waiting"; model.submitMessage()
        model.draft = "typing"
        model.flushRecoverableDrafts()
        XCTAssertEqual(try saved(store).map(\.text), ["on its way\nwaiting\ntyping"])
        try await wait("dispatched") { SendingProtocol.messages.count == 1 }
        SendingProtocol.release()
        try await wait("second") { SendingProtocol.messages.count == 2 }
        XCTAssertEqual(try saved(store).map(\.text), ["waiting\ntyping"])
        model.prepareForTermination()
        XCTAssertEqual(try saved(store).map(\.text), ["waiting\ntyping"], "Quitting keeps text that was not confirmed")
    }

    func testReconnectingTheAccountPutsAMessageOnItsWayBackAndSigningOutRemovesIt() async throws {
        let store = NativeDraftStore(), model = try await model(draftStore: store)
        SendingProtocol.holds = true
        model.draft = "on its way"; model.submitMessage()
        try await wait("dispatched") { SendingProtocol.messages.count == 1 }
        await model.connect(using: account)
        SendingProtocol.release()
        XCTAssertEqual(model.drafts[93], "on its way")
        XCTAssertFalse(model.sending)
        try await wait("live") { model.liveStatus == .live }
        model.selection = 93
        XCTAssertTrue(model.needsDeliveryCheck)
        model.submitMessage()
        try await wait("dispatched again") { SendingProtocol.messages.count == 2 }
        model.signOutLocally()
        SendingProtocol.release()
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertTrue(model.pendingMessages.isEmpty)
        XCTAssertTrue(model.drafts.isEmpty)
        XCTAssertEqual(try saved(store), [])
    }

    func testEncryptedMessagesOnTheirWayStayInMemoryAndLeaveWithTheKeys() async throws {
        struct Keys: Decodable { let password, publicKey, wrappedPrivateKey, wrappedChannelKey: String }
        let url = try XCTUnwrap(Bundle.module.url(forResource: "ChatCrypto", withExtension: "json", subdirectory: "Fixtures"))
        let f = try JSONDecoder().decode(Keys.self, from: Data(contentsOf: url))
        for locks in [false, true] {
            let store = NativeDraftStore(), session = ChatEncryptionSession()
            let model = try await model(draftStore: store, encryption: session)
            try session.unlock(.init(public_key: f.publicKey, private_key_enc: f.wrappedPrivateKey), password: f.password)
            model.channels.append(try JSONDecoder().decode(ChatChannel.self, from: JSONSerialization.data(withJSONObject: [
                "channel_id": 95, "name": "Encrypted", "type": "private", "encrypted": true, "unread": 0, "channel_key_enc": f.wrappedChannelKey])))
            SendingProtocol.holds = true
            model.selection = 95
            model.draft = "secret one"; model.submitMessage()
            model.draft = "secret two"; model.submitMessage()
            try await wait("dispatched") { SendingProtocol.messages.count == 1 }
            XCTAssertFalse(try XCTUnwrap(SendingProtocol.messages.first).contains("secret"))
            model.flushRecoverableDrafts()
            XCTAssertEqual(try saved(store), [])
            XCTAssertNotNil(model.encryptionChangeBlockReason)
            if locks {
                model.lockEncryption()
                XCTAssertTrue(model.pendingMessages.isEmpty)
            }
            SendingProtocol.refusal = 0
            SendingProtocol.release()
            try await wait("failed") { !model.sending }
            XCTAssertEqual(model.drafts[95] ?? "", locks ? "" : "secret one\nsecret two")
            XCTAssertEqual(model.error?.contains("Your draft is kept"), !locks)
            model.flushRecoverableDrafts()
            XCTAssertEqual(try saved(store), [])
            model.lockEncryption()
            XCTAssertNil(model.drafts[95])
            model.signOutLocally()
        }
    }

    // MARK: verification of delivery-1...4
    func testV1UnconfirmedMessageKeepsItsWarningAfterARelaunch() async throws {
        for inFlight in [false, true] {
            let folder = URL(fileURLWithPath: "/private/tmp").appendingPathComponent("rv-drafts-" + UUID().uuidString)
            addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
            let first = try await model(draftStore: NativeDraftStore(directory: folder))
            if inFlight {
                SendingProtocol.holds = true
                first.draft = "A"; first.submitMessage()
                try await wait("dispatched") { SendingProtocol.messages.count == 1 }
            } else {
                SendingProtocol.refusal = 0
                first.draft = "A"; await first.send()
                XCTAssertTrue(first.needsDeliveryCheck)
            }
            first.prepareForTermination()
            let second = try await model(draftStore: NativeDraftStore(directory: folder))
            XCTAssertEqual(second.draft, "A")
            XCTAssertTrue(second.needsDeliveryCheck, "in flight: \(inFlight)")
            second.draft = "A\nB"; second.submitMessage()
            try await wait("finished") { !second.sending }
            XCTAssertEqual(SendingProtocol.messages, [], "Asked first, in flight: \(inFlight)")
            second.draft = "A"
            second.posts.append(try post(401, "A"))
            XCTAssertEqual(second.draft, "", "It did arrive")
        }
    }
    func testV2RefusedSecondTryKeepsTheRecordOfTheFirst() async throws {
        let model = try await model()
        SendingProtocol.refusal = 0
        model.draft = "D"; await model.send()
        XCTAssertTrue(model.needsDeliveryCheck)
        SendingProtocol.refusal = 403; await model.send()
        XCTAssertEqual(model.draft, "D")
        XCTAssertTrue(model.needsDeliveryCheck)
        model.posts.append(try post(402, "D"))
        XCTAssertEqual(model.draft, "", "The first try arrived")
        // A confirmed second try settles it.
        SendingProtocol.refusal = 0; model.draft = "E"; await model.send()
        SendingProtocol.refusal = nil; await model.send()
        XCTAssertFalse(model.needsDeliveryCheck)
    }
    func testV2WaitingSecondTryThatNeverLeavesKeepsTheRecord() async throws {
        let model = try await model()
        SendingProtocol.refusal = 0
        model.draft = "A"; await model.send()
        SendingProtocol.holds = true
        model.selection = 94; model.draft = "other"; model.submitMessage()
        try await wait("dispatched") { SendingProtocol.messages.count == 2 }
        model.selection = 93; model.submitMessage()
        XCTAssertEqual(model.draft, "")
        SendingProtocol.refusal = 403; SendingProtocol.release(); SendingProtocol.holds = false
        try await wait("finished") { !model.sending }
        XCTAssertEqual(SendingProtocol.messages, ["A", "other"])
        XCTAssertEqual(model.draft, "A")
        XCTAssertTrue(model.needsDeliveryCheck)
    }
    func testV3TheWarningFollowsTheAttemptedText() async throws {
        let model = try await model()
        SendingProtocol.refusal = 0; SendingProtocol.holds = true
        model.draft = "Apple"; model.submitMessage()
        try await wait("dispatched") { SendingProtocol.messages.count == 1 }
        model.draft = "Banana"
        SendingProtocol.release(); SendingProtocol.holds = false
        try await wait("finished") { !model.sending }
        XCTAssertEqual(model.draft, "Apple\nBanana"); XCTAssertTrue(model.needsDeliveryCheck)
        model.draft = "Banana"
        XCTAssertFalse(model.needsDeliveryCheck, "Banana was never sent")
        model.draft = "Apple"; await model.send()
        model.draft = ChatComposerEdit.format(.bold, text: model.draft, selection: NSRange(location: 0, length: 5)).text
        XCTAssertEqual(model.draft, "*Apple*")
        XCTAssertTrue(model.needsDeliveryCheck, "Apple may have been sent")
        model.draft = "Aple"
        XCTAssertTrue(model.needsDeliveryCheck, "A small correction does not answer the question")
    }
    func testV4ASlowServerClockDoesNotHideAnArrivedMessage() async throws {
        let model = try await model()
        SendingProtocol.refusal = 0
        model.draft = "A"; await model.send()
        model.posts.append(try post(401, "A", sent: Date().addingTimeInterval(-180)))
        XCTAssertEqual(model.draft, "")
        XCTAssertFalse(model.needsDeliveryCheck)
    }
    /// Guards against dropping the date test whenever `after` is above 0.
    func testV4AnOlderMessageLoadedAfterReadingEarlierHistoryIsNotTheAnswer() async throws {
        let model = try await model()
        model.viewingMessageContext = true
        SendingProtocol.refusal = 0
        model.draft = "ok"; await model.send()
        XCTAssertEqual(model.deliveryChecks.attempts.values.first?.after, 100)
        model.viewingMessageContext = false
        model.posts.append(try post(150, "ok", sent: Date().addingTimeInterval(-86_400)))
        XCTAssertEqual(model.draft, "ok", "Yesterday's message is not this one")
        XCTAssertTrue(model.needsDeliveryCheck)
    }

    func testSharedCaptionReachesEveryFileAndClearsTheDraftOnce() async throws {
        let model = try await model()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("caption-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let files = ["a.txt", "b.txt", "c.txt"].map { folder.appendingPathComponent($0) }
        for file in files { try Data("sample".utf8).write(to: file) }
        model.draft = "@u:10 see these\n"
        model.stageAttachments(files)
        let batch = try XCTUnwrap(model.attachmentBatch)
        batch.setSharesCaption(true)
        XCTAssertEqual(batch.sharedCaption, "@u:10 see these\n")
        // The file that first carried the draft is gone, but its text is still sent.
        model.removeAttachment(batch.items[0].id, from: batch)
        model.sendAttachmentBatch()
        for _ in 0..<300 where !model.uploads.jobs.isEmpty { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertNil(model.attachmentBatch); XCTAssertTrue(model.uploads.jobs.isEmpty)
        XCTAssertEqual(SendingProtocol.uploads.count, 2)
        for body in SendingProtocol.uploads {
            XCTAssertTrue(body.contains("@u:10 see these"))
            XCTAssertFalse(body.contains("@u:10 see these\n\r"), "The caption is trimmed as it is sent")
        }
        XCTAssertEqual(model.draft, "")
    }
}

private final class SendingProtocol: URLProtocol {
    static var refusal: Int?
    static var messages: [String] = []
    static var threads: [String] = []
    static var uploads: [String] = []
    static var holds = false
    private static var held: [() -> Void] = []
    static func reset() { refusal = nil; messages = []; threads = []; uploads = []; holds = false; held = [] }
    static func release() { let answers = held; held = []; answers.forEach { $0() } }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        var bytes = request.httpBody ?? Data()
        if bytes.isEmpty, let stream = request.httpBodyStream {
            stream.open(); defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 4096)
            while true { let n = stream.read(&buffer, maxLength: buffer.count); if n <= 0 { break }; bytes.append(contentsOf: buffer.prefix(n)) }
        }
        let api = request.url!.lastPathComponent
        if api == "style.css" {
            let css = ".sticker-dog_01{width:64px;height:64px;background-image:url(images/sticker/1x/dog.png);background-position:0 0;}"
            respond(Data(css.utf8), type: "text/css"); return
        }
        if api == "config" { finish(["libs.skip.js": ["SYNO.SDS.Chat.SocketIO": ["version": "synthetic"]]]); return }
        let multipart = request.value(forHTTPHeaderField: "Content-Type")?.hasPrefix("multipart/form-data") == true
        var query = URLComponents()
        if !multipart { query.percentEncodedQuery = String(decoding: bytes, as: UTF8.self) }
        let fields = Dictionary((query.queryItems ?? []).map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { $1 })
        switch api {
        case "SYNO.API.Info":
            let names = ["SYNO.Chat.User", "SYNO.Chat.Channel", "SYNO.Chat.Misc", "SYNO.Chat.Post", "SYNO.Chat.Sticker", "SYNO.Chat.Admin.Setting"]
            ok(Dictionary(uniqueKeysWithValues: names.map { ($0, ["path": "entry.cgi", "minVersion": 1, "maxVersion": 8, "requestFormat": "JSON"] as [String: Any]) }))
        case "SYNO.Chat.User": ok(["users": [["user_id": 10, "username": "synthetic", "nickname": "Synthetic Peter", "type": "human", "human_type": "dsm"]]])
        case "SYNO.Chat.Channel": ok(["channels": [["channel_id": 93, "name": "Synthetic", "type": "open", "encrypted": false, "unread": 0, "is_joined": true],
                                                         ["channel_id": 94, "name": "Other", "type": "open", "encrypted": false, "unread": 0, "is_joined": true]]])
        case "SYNO.Chat.Misc": ok(["acls": []])
        case "SYNO.Chat.Admin.Setting": ok(["file_size_limit": 1])
        case "SYNO.Chat.Sticker": ok(["categories": [["category_id": 1, "name": "Dogs", "stickers": [["sticker_id": 1, "name": "dog_01"]]]]])
        case "SYNO.Chat.Post":
            if multipart {
                Self.uploads.append(String(decoding: bytes, as: UTF8.self))
                ok(["post_id": 300 + Self.uploads.count, "channel_id": 93, "thread_id": 0, "creator_id": 10, "type": "file", "message": "Synthetic", "create_at": 300])
            } else if fields["method"] == "create" {
                func text(_ key: String) -> String { (try? JSONDecoder().decode(String.self, from: Data((fields[key] ?? "").utf8))) ?? "" }
                Self.messages.append(text("message"))
                Self.threads.append(fields["thread_id"] ?? "")
                let id = 200 + Self.messages.count
                let answer: () -> Void = { [self] in
                    switch Self.refusal {
                    case 0?: client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
                    case let code?: finish(["success": false, "error": ["code": code]])
                    case nil:
                        ok(["post_id": id, "channel_id": Int64(fields["channel_id"] ?? "") ?? 93, "thread_id": Int64(fields["thread_id"] ?? "0") ?? 0, "creator_id": 10,
                            "type": text("type"), "message": text("message"), "create_at": 200])
                    }
                }
                if Self.holds { Self.held.append(answer) } else { answer() }
            } else {
                let root: [String: Any] = ["post_id": 100, "channel_id": 93, "creator_id": 10, "type": "normal", "message": "Synthetic root", "thread_id": 0, "create_at": 100]
                ok(["posts": fields["thread_id"] == "100" ? [] : [root]])
            }
        default: finish(["success": false, "error": ["code": 102]])
        }
    }
    private func ok(_ data: [String: Any]) { finish(["success": true, "data": data]) }
    private func finish(_ value: [String: Any]) { respond(try! JSONSerialization.data(withJSONObject: value), type: "application/json") }
    private func respond(_ data: Data, type: String) {
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": type])!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@MainActor private final class SendingSocket: ChatSocketTransport {
    let messages: AsyncThrowingStream<URLSessionWebSocketTask.Message, Error>
    private let output: AsyncThrowingStream<URLSessionWebSocketTask.Message, Error>.Continuation
    init() {
        var source: AsyncThrowingStream<URLSessionWebSocketTask.Message, Error>.Continuation!
        messages = AsyncThrowingStream { source = $0 }
        output = source
    }
    func resume() {
        output.yield(.string("0{\"pingInterval\":25000,\"pingTimeout\":60000}"))
        output.yield(.string("40"))
        output.yield(.string("42[\"client.init\",{\"id\":\"synthetic\"}]"))
    }
    func send(_ message: URLSessionWebSocketTask.Message) async throws {}
    func cancel() { output.finish(throwing: CancellationError()) }
}
