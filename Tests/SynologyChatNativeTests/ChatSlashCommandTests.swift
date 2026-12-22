import AppKit
import SwiftUI
import XCTest
@testable import SynologyChatNative

@MainActor final class ChatSlashCommandTests: XCTestCase {
    private var openedHelp: [URL] = []
    override func setUp() { super.setUp(); SlashProtocol.reset() }
    private func api() async throws -> ChatAPIClient {
        let c = URLSessionConfiguration.ephemeral; c.protocolClasses = [SlashProtocol.self]
        let api = try ChatAPIClient(session: .init(baseURL: URL(string: "https://slash.invalid")!, sid: "synthetic", synoToken: "synthetic"), network: URLSession(configuration: c))
        try await api.discover(); return api
    }
    private func users() throws -> [ChatUser] { try JSONDecoder().decode(UserList.self, from: JSONSerialization.data(withJSONObject: ["users": SlashProtocol.users])).users }
    private func model(journal:ChatSlashActionJournal? = nil,scope:String? = nil) async throws -> NativeChatPreviewModel {
        let model = NativeChatPreviewModel(client: try await api(), restoreNotificationPreference: false,slashActionJournal:journal)
        model.directory = try users(); model.channels = [try JSONDecoder().decode(ChatChannel.self, from: JSONSerialization.data(withJSONObject: SlashProtocol.channel))]
        model.connected = true; model.liveStatus = .live; model.selection = 93
        model.openHelpPage = { [weak self] in self?.openedHelp.append($0); return true }
        if let scope { model.restoreSlashRecovery(scope:scope) }
        addTeardownBlock { @MainActor in model.signOutLocally() }; return model
    }
    private func invocation(_ model: NativeChatPreviewModel, message: String = "/jitsi") async throws -> (NativeSlashCommandRequest, ChatSlashCommand) {
        model.draft = message; try await model.prepareSlashCommands(fromComposer: true)
        let request = try XCTUnwrap(model.slashCommandRequest)
        return (request, try XCTUnwrap(request.commands.first { $0.name == "jitsi" }))
    }
    func testSyntaxMatchesOfficialPrefixAndCompletionPreservesArguments() {
        XCTAssertEqual(ChatSlashSyntax.name("/jitsi extra 👋"), "jitsi"); XCTAssertEqual(ChatSlashSyntax.name("/jitsi.extra"), "jitsi")
        XCTAssertNil(ChatSlashSyntax.name(" /jitsi")); XCTAssertNil(ChatSlashSyntax.name("/"))
        for text in ["/jitsi", "/jitsi room", "/jitsi\nroom", "/jitsi\u{a0}room"] { XCTAssertTrue(ChatSlashSyntax.isComplete(text), text) }
        for text in ["/jitsi.extra", "/jitsi/room", "/jitsi, room", "/jitsi\u{301}", " /jitsi", "/"] { XCTAssertFalse(ChatSlashSyntax.isComplete(text), text) }
        XCTAssertTrue(ChatSlashSyntax.isBare("/help \n")); XCTAssertFalse(ChatSlashSyntax.isBare("/help me")); XCTAssertFalse(ChatSlashSyntax.isBare("/help/index.html"))
        XCTAssertFalse(ChatSlashSyntax.validName("bad name")); XCTAssertFalse(ChatSlashSyntax.validName("é"))
        XCTAssertEqual(ChatSlashSyntax.completing("/ji room", with: "jitsi"), "/jitsi room")
        XCTAssertEqual(ChatSlashSyntax.completing("/", with: "help"), "/help ")
        XCTAssertEqual(ChatSlashSyntax.arguments("/nickname Peter Cousins"), "Peter Cousins")
    }
    func testSuggestionsRankCommandsWithinGroupsBeforeTruncating() throws {
        let commands = try ChatSlashCommand.catalogue(users: users(), encrypted: false)
        func names(_ query: String) -> [String] {
            ChatSlashCommand.suggestions(in: commands, query: query).map(\.command.name)
        }
        XCTAssertEqual(names("Hp"), ["help"])
        XCTAssertEqual(names("JS"), ["jitsi"])
        XCTAssertEqual(names("xp"), [])
        XCTAssertEqual(names(""), ["help", "myphoto", "nickname", "jitsi"])
        let many = (0..<120).map { index in
            ChatSlashCommand(name: String(format: "test%03d", index), description: "", usage: "",
                             kind: .server(Int64(index + 10)), endpointFingerprint: nil)
        }
        XCTAssertEqual(ChatSlashCommand.suggestions(in: many.reversed(), query: "T").map(\.command.name), many.prefix(100).map(\.name))
        XCTAssertEqual(ChatSlashCommand.suggestions(in: many, query: "t119").map(\.command.name), ["test119"])
        let overlap = ["slowHelp", "helpdesk", "hp"].map {
            ChatSlashCommand(name: $0, description: "", usage: "", kind: .server(20), endpointFingerprint: nil)
        }
        XCTAssertEqual(ChatSlashCommand.suggestions(in: commands + overlap, query: "Hp").map(\.command.name),
                       ["help", "hp", "helpdesk", "slowHelp"])
    }

    func testCommandOverflowReflectsFilteredMatchesInEachGroup() throws {
        let builtins = try ChatSlashCommand.catalogue(users: [], encrypted: false)
        let integrations = (0..<101).map { index in
            ChatSlashCommand(name: String(format: "task%03d", index), description: "", usage: "",
                             kind: .server(Int64(index + 1)), endpointFingerprint: nil)
        }
        for count in [0, 99, 100, 101] {
            let matches = ChatSlashCommand.suggestions(in: builtins + integrations.prefix(count), query: "")
            XCTAssertEqual(matches.count, builtins.count + min(count, 100))
            XCTAssertEqual(matches.filter(\.hasMoreInGroup).map(\.command.name), count == 101 ? ["task099"] : [])
        }
        let narrowed = ChatSlashCommand.suggestions(in: integrations, query: "task100")
        XCTAssertEqual(narrowed.map(\.command.name), ["task100"])
        XCTAssertFalse(try XCTUnwrap(narrowed.first).hasMoreInGroup)
    }

    func testPagingCountsTheOverflowRowAndSkipsItInTheDirectionOfTravel() {
        let commands: [String?] = (0..<100).map { String($0) }
        func page(_ rows: [String?], _ from: String, forward: Bool = true) -> String? {
            ChatSuggestionNavigation.selection(in: rows, from: from, moving: forward ? 8 : -8)
        }
        XCTAssertEqual(page(commands, "96"), "99")
        let withFooter = commands + [nil]
        XCTAssertEqual(page(withFooter, "96"), "0")
        XCTAssertEqual(page(withFooter, "91"), "99")
        XCTAssertEqual(page(withFooter, "0", forward: false), "99")
        let twoGroups = withFooter + ["next", "last"]
        XCTAssertEqual(page(twoGroups, "92"), "next")
        XCTAssertEqual(page(twoGroups, "next", forward: false), "93")
    }

    func testCommandCompletionReplacesOnlyTheLeadingNameAtTheActiveCaret() throws {
        let command = try XCTUnwrap(ChatSlashCommand.catalogue(users: [], encrypted: false).first { $0.name == "help" })
        let text = "/HpOLD 👋 reply"
        let caret = NSRange(location: 3, length: 0)
        let token = try XCTUnwrap(ChatSlashSyntax.completionTrigger(text: text, selection: caret))
        XCTAssertEqual(token.query, "Hp")
        XCTAssertEqual(token.range, NSRange(location: 0, length: 6))
        XCTAssertEqual(ChatSlashSyntax.insert(command, trigger: token, text: text, selection: caret),
                       .init(text: "/help 👋 reply", selection: NSRange(location: 6, length: 0)))
        XCTAssertNil(ChatSlashSyntax.insert(command, trigger: token, text: "/new 👋 reply", selection: caret))
        for literal in [" /Hp", "note /Hp", "//Hp", "/tmp/path", "/he.lp", "/help 已", "/help\n/Hp", "/help "] {
            XCTAssertNil(ChatSlashSyntax.completionTrigger(text: literal, selection: NSRange(location: literal.utf16.count, length: 0)))
        }
        XCTAssertNil(ChatSlashSyntax.completionTrigger(text: "/Hp", selection: NSRange(location: 1, length: 2)))
        XCTAssertEqual(ChatSlashSyntax.completionTrigger(text: "/", selection: NSRange(location: 1, length: 0))?.query, "")
    }

    func testUserCatalogueFiltersDisabledAndEncryptedJitsiAndNeverRetainsEndpointSecret() throws {
        let users = try users(), commands = try ChatSlashCommand.catalogue(users: users, encrypted: false)
        XCTAssertEqual(commands.map(\.name), ["help", "jitsi", "myphoto", "nickname"])
        XCTAssertEqual(commands.first { $0.name == "jitsi" }?.kind, .server(3))
        XCTAssertEqual(try ChatSlashCommand.catalogue(users: users, encrypted: true).map(\.name), ["help", "myphoto", "nickname"])
        XCTAssertNotNil(users.last?.slash_props?.endpointFingerprint); XCTAssertFalse(String(describing: users.last).contains("secret-token"))
        SlashProtocol.disabled = true
        XCTAssertEqual(try ChatSlashCommand.catalogue(users: self.users(), encrypted: false).map(\.name), ["help", "myphoto", "nickname"])
        let malformed = try JSONDecoder().decode(ChatUser.self, from: Data(#"{"user_id":3,"nickname":"Malformed","type":"bot","bot_type":"slash","slash_props":42}"#.utf8))
        XCTAssertNil(malformed.slash_props?.cmd)
        XCTAssertThrowsError(try ChatSlashCommand.catalogue(users: users + [users[0]], encrypted: false))
    }
    func testServerCommandsWinOverBuiltInOnesAndTheFirstOfTwoIsKept() throws {
        func bot(_ id: Int, _ name: String) throws -> ChatUser {
            try JSONDecoder().decode(ChatUser.self, from: JSONSerialization.data(withJSONObject:
                ["user_id": id, "nickname": name, "type": "bot", "bot_type": "slash", "slash_props": ["cmd": name]]))
        }
        let commands = try ChatSlashCommand.catalogue(users: [bot(8, "help"), bot(9, "weather"), bot(4, "weather")], encrypted: false)
        XCTAssertEqual(commands.map(\.name), ["help", "myphoto", "nickname", "weather"])
        XCTAssertEqual(commands.map(\.kind), [.server(8), .photo, .nickname, .server(9)])
    }
    func testExecuteV2WireForwardsFullTextAndOmitsThreadAndConnectionIDs() async throws {
        let api = try await api(), response = try await api.executeSlashCommand(channelID: 93, userID: 3, message: "/jitsi room 👋")
        XCTAssertEqual(response.message, "Synthetic local response")
        let fields = try XCTUnwrap(SlashProtocol.lastExecute)
        XCTAssertEqual(fields["version"], "2"); XCTAssertEqual(fields["channel_id"], "93"); XCTAssertEqual(fields["user_id"], "3")
        XCTAssertEqual(try JSONDecoder().decode(String.self, from: Data(try XCTUnwrap(fields["message"]).utf8)), "/jitsi room 👋"); XCTAssertNil(fields["thread_id"]); XCTAssertNil(fields["conn_id"])
        do { _ = try await api.executeSlashCommand(channelID: 93, userID: 3, message: "ordinary text"); XCTFail("Literal text executed") } catch { }
        XCTAssertEqual(SlashProtocol.executes, 1)
    }
    func testSendInterceptsHelpWithoutPosting() async throws {
        let model = try await model(); model.draft = "/help"
        await model.send(); XCTAssertNil(model.slashCommandRequest); XCTAssertEqual(openedHelp, [MenuBuilder.helpPage])
        XCTAssertEqual(model.draft, "")
        try await model.prepareSlashCommands(); let request = try XCTUnwrap(model.slashCommandRequest), help = try XCTUnwrap(request.commands.first { $0.name == "help" })
        _ = try await model.executeSlashCommand(request, command: help, message: "/help")
        XCTAssertEqual(openedHelp, [MenuBuilder.helpPage, MenuBuilder.helpPage]); XCTAssertEqual(SlashProtocol.executes, 0); XCTAssertEqual(SlashProtocol.postCreates, 0)
    }
    func testTextThatOnlyLooksLikeACommandIsSentAsAnOrdinaryMessage() async throws {
        let model = try await model()
        for text in ["/usr/local/bin is the folder", "/unknown kept"] {
            model.draft = text
            let handled = try await model.prepareSlashCommands(fromComposer: true)
            XCTAssertFalse(handled, text); XCTAssertNil(model.slashCommandRequest); XCTAssertEqual(model.draft, text)
        }
        XCTAssertEqual(SlashProtocol.executes, 0)
    }
    func testAnEditWhileCheckingTheCommandNameIsNeverSent() async throws {
        let model = try await model(); model.draft = "/unknown first"
        SlashProtocol.holdUsers = true
        let started = expectation(description: "Command names requested"); SlashProtocol.onUsers = { started.fulfill() }
        let preparation = Task { try await model.prepareSlashCommands(fromComposer: true) }
        await fulfillment(of: [started], timeout: 2)
        model.draft = "Different text"; try XCTUnwrap(SlashProtocol.heldUsers).finish(["success": true, "data": ["users": SlashProtocol.users]]); SlashProtocol.heldUsers = nil
        do { _ = try await preparation.value; XCTFail("Approved text that was never checked") } catch is CancellationError { }
        XCTAssertEqual(model.draft, "Different text")
    }
    func testSuccessfulRunClearsOnlyUnchangedOriginAndToolbarKeepsUnsentMessage() async throws {
        let model = try await model(), (request, command) = try await invocation(model)
        _ = try await model.executeSlashCommand(request, command: command, message: "/jitsi")
        XCTAssertEqual(model.draft, ""); XCTAssertTrue(model.uncertainSlashInvocations.isEmpty)
        model.dismissSlashCommands(); model.draft = "Keep normal unsent message"
        try await model.prepareSlashCommands(); let palette = try XCTUnwrap(model.slashCommandRequest)
        _ = try await model.executeSlashCommand(palette, command: command, message: "/jitsi")
        XCTAssertEqual(model.draft, "Keep normal unsent message"); XCTAssertEqual(SlashProtocol.executes, 2)
    }
    func testEmptyAcknowledgedResponseHasVisibleFeedbackAndStillConsumesTheCommand() async throws {
        let model = try await model(), (request, command) = try await invocation(model)
        SlashProtocol.responseMessage = ""
        let result = try await model.executeSlashCommand(request, command: command, message: "/jitsi")
        XCTAssertEqual(result.message, ""); XCTAssertTrue(result.displayMessage.hasPrefix("Command sent."))
        XCTAssertEqual(model.draft, ""); XCTAssertTrue(model.uncertainSlashInvocations.isEmpty); XCTAssertEqual(SlashProtocol.executes, 1)
    }
    func testChangedEndpointMembersOrSourceTypePreventDispatch() async throws {
        let model = try await model(), (request, command) = try await invocation(model)
        SlashProtocol.endpoint += "-changed"
        do { _ = try await model.executeSlashCommand(request, command: command, message: "/jitsi"); XCTFail("Changed endpoint accepted") } catch let e as ChatSlashFailure { XCTAssertFalse(e.uncertain) }
        SlashProtocol.endpoint = "https://configured.invalid/secret-token"; SlashProtocol.members = [10]
        do { _ = try await model.executeSlashCommand(request, command: command, message: "/jitsi"); XCTFail("Changed members accepted") } catch { }
        SlashProtocol.members = [10, 6]; SlashProtocol.channel["type"] = "private"
        do { _ = try await model.executeSlashCommand(request, command: command, message: "/jitsi"); XCTFail("Changed type accepted") } catch { }
        XCTAssertEqual(SlashProtocol.executes, 0); XCTAssertTrue(model.uncertainSlashInvocations.isEmpty)
    }
    func testLostReplyBlocksSameInvocationAcrossReopenedSheetsWithoutAutoRetry() async throws {
        let model = try await model(), (request, command) = try await invocation(model); SlashProtocol.loseReply = true
        do { _ = try await model.executeSlashCommand(request, command: command, message: "/jitsi"); XCTFail("Lost response confirmed") } catch let e as ChatSlashFailure { XCTAssertTrue(e.uncertain) }
        XCTAssertEqual(model.draft, "/jitsi"); XCTAssertEqual(model.uncertainSlashInvocations.count, 1)
        model.dismissSlashCommands(); let (newRequest, newCommand) = try await invocation(model)
        do { _ = try await model.executeSlashCommand(newRequest, command: newCommand, message: "/jitsi"); XCTFail("Repeated command") } catch { }
        XCTAssertEqual(SlashProtocol.executes, 1)
    }
    func testThreadCommandUsesConversationDestinationAndClearsOnlyReplyDraft() async throws {
        let model = try await model()
        let root = try JSONDecoder().decode(ChatPost.self, from: Data(#"{"post_id":500,"channel_id":93,"creator_id":6,"type":"normal","message":"Synthetic root","create_at":1000}"#.utf8))
        model.threadRoot = root; model.draft = "Keep main draft"; model.replyDraft = "/jitsi"
        try await model.prepareSlashCommands(inThread: true, fromComposer: true)
        let request = try XCTUnwrap(model.slashCommandRequest), command = try XCTUnwrap(request.commands.first { $0.name == "jitsi" })
        XCTAssertEqual(request.rootID, 500); _ = try await model.executeSlashCommand(request, command: command, message: "/jitsi")
        XCTAssertEqual(model.replyDraft, ""); XCTAssertEqual(model.draft, "Keep main draft"); XCTAssertNil(SlashProtocol.lastExecute?["thread_id"])
    }
    func testReplyCommandReviewAttachesToThreadAndReturnsToItsDraft() async throws {
        let model = try await model()
        let root = try JSONDecoder().decode(ChatPost.self, from: Data(#"{"post_id":500,"channel_id":93,"creator_id":6,"type":"normal","message":"Synthetic root","create_at":1000}"#.utf8))
        model.posts = [root]
        model.draft = "Keep main draft"
        let chat = NativeChatPreviewView(model: model, appearancePreferences: NativeAppearancePreferences(defaults: nil))
        let host = NSHostingView(rootView: chat.usingNativeMessageViewport())
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 800),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.contentView = host
        window.orderBack(nil)
        defer { window.orderOut(nil); window.contentView = nil; window.close() }
        func waitUntil(_ condition: () -> Bool) async throws {
            for _ in 0..<100 {
                if condition() { return }
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTFail("The command review did not reach the expected sheet")
        }

        model.threadRoot = root
        model.replyDraft = "/help"
        try await waitUntil { window.attachedSheet != nil }
        let thread = try XCTUnwrap(window.attachedSheet)
        try await model.prepareSlashCommands(inThread: true, fromComposer: true)
        try await waitUntil { thread.attachedSheet != nil }
        XCTAssertTrue(thread.attachedSheet?.sheetParent === thread)
        model.dismissSlashCommands()
        try await waitUntil { thread.attachedSheet == nil }
        XCTAssertTrue(window.attachedSheet === thread)
        XCTAssertEqual(model.threadRoot?.id, root.id)
        XCTAssertEqual(model.draft, "Keep main draft")
        XCTAssertEqual(model.replyDraft, "/help")
    }

    func testClosingThreadRetiresItsReviewWithoutClearingDraftOrDismissingNewerReview() async throws {
        let model = try await model()
        let root = try JSONDecoder().decode(ChatPost.self, from: Data(#"{"post_id":500,"channel_id":93,"creator_id":6,"type":"normal","message":"Synthetic root","create_at":1000}"#.utf8))
        model.threadRoot = root
        model.replyDraft = "/help"
        try await model.prepareSlashCommands(inThread: true, fromComposer: true)
        let old = try XCTUnwrap(model.slashCommandRequest)
        model.closeThread()
        XCTAssertNil(model.slashCommandRequest)
        XCTAssertEqual(model.threadDrafts[500], "/help")
        try await model.prepareSlashCommands()
        let next = try XCTUnwrap(model.slashCommandRequest)
        model.dismissSlashCommands(ifCurrent: old.id)
        XCTAssertEqual(model.slashCommandRequest?.id, next.id)
        model.selection = nil
        XCTAssertNil(model.slashCommandRequest)
        XCTAssertEqual(SlashProtocol.executes, 0)
    }

    func testLatePreparationAfterSelectionChangeCannotOpenStaleSheet() async throws {
        let model = try await model(), read = expectation(description: "Catalogue held"); SlashProtocol.holdUsers = true; SlashProtocol.onUsers = { read.fulfill() }
        let task = Task { try await model.prepareSlashCommands() }
        await fulfillment(of: [read], timeout: 2); model.selection = nil; SlashProtocol.heldUsers?.finish(["success": true, "data": ["users": SlashProtocol.users]]); SlashProtocol.heldUsers = nil
        do { try await task.value; XCTFail("Stale sheet opened") } catch is CancellationError { }
        XCTAssertNil(model.slashCommandRequest); XCTAssertFalse(model.slashBusy); XCTAssertEqual(SlashProtocol.executes, 0)
    }
    func testCancellationAfterDispatchRetainsUnknownAndDoesNotClearDraft() async throws {
        let model = try await model(), (request, command) = try await invocation(model), sent = expectation(description: "Command held")
        SlashProtocol.holdExecute = true; SlashProtocol.onExecute = { sent.fulfill() }
        let task = Task { try await model.executeSlashCommand(request, command: command, message: "/jitsi") }
        await fulfillment(of: [sent], timeout: 2); task.cancel(); SlashProtocol.heldExecute?.finish(["success": true, "data": [:]]); SlashProtocol.heldExecute = nil
        do { _ = try await task.value; XCTFail("Cancelled result published") } catch { }
        XCTAssertEqual(model.draft, "/jitsi"); XCTAssertEqual(model.uncertainSlashInvocations.count, 1); XCTAssertFalse(model.slashBusy)
    }
    func testSlashPreparationAndReceiptPreserveAReencodedDraft() async throws {
        let model = try await model()
        let original = "/jitsi Caf\u{e9}", revision = "/jitsi Cafe\u{301}"
        model.draft = original
        let read = expectation(description: "Reading slash command catalogue")
        SlashProtocol.holdUsers = true
        SlashProtocol.onUsers = { read.fulfill() }
        let preparation = Task { try await model.prepareSlashCommands(fromComposer: true) }
        await fulfillment(of: [read], timeout: 2)
        model.draft = revision
        SlashProtocol.holdUsers = false
        try XCTUnwrap(SlashProtocol.heldUsers).finish(["success": true, "data": ["users": SlashProtocol.users]])
        do { try await preparation.value; XCTFail("Opened a review for an older draft") } catch is CancellationError {}
        XCTAssertNil(model.slashCommandRequest)
        model.dismissSlashCommands()

        let (request, command) = try await invocation(model, message: original)
        let sent = expectation(description: "Waiting for command receipt")
        SlashProtocol.holdExecute = true
        SlashProtocol.onExecute = { sent.fulfill() }
        let dispatch = Task { try await model.executeSlashCommand(request, command: command, message: original) }
        await fulfillment(of: [sent], timeout: 2)
        model.draft = revision
        try XCTUnwrap(SlashProtocol.heldExecute).finish(["success": true, "data": [:]])
        _ = try await dispatch.value
        XCTAssertEqual(Array(model.draft.utf8), Array(revision.utf8))
    }
    func testLateAcknowledgementClearsOnlyTheOriginThreadDraft() async throws {
        let model = try await model()
        func root(_ id: Int64) throws -> ChatPost { try JSONDecoder().decode(ChatPost.self, from: JSONSerialization.data(withJSONObject: ["post_id": id, "channel_id": 93, "creator_id": 6, "type": "normal", "message": "Synthetic root", "create_at": 1000])) }
        model.threadRoot = try root(500); model.replyDraft = "/jitsi"
        try await model.prepareSlashCommands(inThread: true, fromComposer: true)
        let request = try XCTUnwrap(model.slashCommandRequest), command = try XCTUnwrap(request.commands.first { $0.name == "jitsi" }), sent = expectation(description: "Command held")
        SlashProtocol.holdExecute = true; SlashProtocol.onExecute = { sent.fulfill() }
        let task = Task { try await model.executeSlashCommand(request, command: command, message: "/jitsi") }
        await fulfillment(of: [sent], timeout: 2)
        model.threadRoot = try root(501); model.replyDraft = "/jitsi"
        SlashProtocol.heldExecute?.finish(["success": true, "data": [:]]); SlashProtocol.heldExecute = nil
        _ = try await task.value
        XCTAssertEqual(model.threadDrafts[500], ""); XCTAssertEqual(model.replyDraft, "/jitsi"); XCTAssertEqual(model.threadRoot?.id, 501); XCTAssertEqual(SlashProtocol.executes, 1)
    }
    func testSignOutAfterDispatchCannotPublishOldResponseOrClearNewState() async throws {
        let model = try await model(), (request, command) = try await invocation(model), sent = expectation(description: "Command held")
        SlashProtocol.holdExecute = true; SlashProtocol.onExecute = { sent.fulfill() }
        let task = Task { try await model.executeSlashCommand(request, command: command, message: "/jitsi") }
        await fulfillment(of: [sent], timeout: 2); model.signOutLocally(); SlashProtocol.heldExecute?.finish(["success": true, "data": [:]]); SlashProtocol.heldExecute = nil
        do { _ = try await task.value; XCTFail("Old response published") } catch is CancellationError { }
        XCTAssertNil(model.slashCommandRequest); XCTAssertTrue(model.uncertainSlashInvocations.isEmpty); XCTAssertFalse(model.slashBusy)
    }
    private func recoveryFolder() throws -> URL {
        let folder = URL(fileURLWithPath:"/private/tmp").appendingPathComponent("native-slash-recovery-" + UUID().uuidString)
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
        addTeardownBlock { try? FileManager.default.removeItem(at:folder) }
        return folder
    }
    func testUnknownSlashResultSurvivesNewModelAndExplicitAcknowledgementNeverResends() async throws {
        let directory = try recoveryFolder(),scope = String(repeating:"a",count:64)
        let first = try await model(journal:.init(directory:directory),scope:scope)
        let (request,command) = try await invocation(first,message:"/jitsi private synthetic argument")
        SlashProtocol.loseReply = true
        do { _ = try await first.executeSlashCommand(request,command:command,message:request.initialText);XCTFail("Lost reply confirmed") } catch { }
        XCTAssertEqual(SlashProtocol.executes,1);first.signOutLocally()
        let second = try await model(journal:.init(directory:directory),scope:scope)
        XCTAssertEqual(second.pendingSlashInvocations.count,1)
        let (restored,restoredCommand) = try await invocation(second,message:request.initialText)
        do { _ = try await second.executeSlashCommand(restored,command:restoredCommand,message:restored.initialText);XCTFail("Restored command replayed") } catch { }
        XCTAssertEqual(SlashProtocol.executes,1)
        let receipt = try XCTUnwrap(second.pendingSlashInvocations.values.first)
        try second.acknowledgeSlashOutcome(receipt,request:restored)
        XCTAssertEqual(SlashProtocol.executes,1);XCTAssertTrue(second.pendingSlashInvocations.isEmpty)
        XCTAssertTrue(try ChatSlashActionJournal(directory:directory).activate(scope:scope).isEmpty)
        SlashProtocol.loseReply = false
        _ = try await second.executeSlashCommand(restored,command:restoredCommand,message:restored.initialText)
        XCTAssertEqual(SlashProtocol.executes,2)
        XCTAssertTrue(try ChatSlashActionJournal(directory:directory).activate(scope:scope).isEmpty)
    }
    func testRecoveryStorageReadAndWriteFailuresBlockDispatchButLeaveLocalHelpAvailable() async throws {
        let directory = try recoveryFolder(),scope = String(repeating:"b",count:64)
        let model = try await model(journal:.init(directory:directory),scope:scope)
        let (request,command) = try await invocation(model)
        let file = directory.appendingPathComponent(scope + ".json")
        try Data("invalid synthetic record".utf8).write(to:file)
        do { _ = try await model.executeSlashCommand(request,command:command,message:"/jitsi");XCTFail("Unsaved operation sent") } catch { }
        XCTAssertNotNil(model.slashRecoveryError);XCTAssertEqual(SlashProtocol.executes,0)
        do { try model.refreshSlashRecovery(request);XCTFail("Invalid record loaded") } catch { }
        XCTAssertNotNil(model.slashRecoveryError)
        let help = try XCTUnwrap(request.commands.first { $0.kind == .help })
        _ = try await model.executeSlashCommand(request,command:help,message:"/help")
        XCTAssertEqual(SlashProtocol.executes,0)
        try FileManager.default.removeItem(at:file)
        try model.refreshSlashRecovery(request);XCTAssertNil(model.slashRecoveryError)
        _ = try await model.executeSlashCommand(request,command:command,message:"/jitsi")
        XCTAssertEqual(SlashProtocol.executes,1)
    }
    func testAcknowledgedCommandWithFailedReceiptRetirementRemainsBlockedUntilExplicitResolution() async throws {
        let directory = try recoveryFolder(),scope = String(repeating:"c",count:64)
        let model = try await model(journal:.init(directory:directory),scope:scope)
        let (request,command) = try await invocation(model),started = expectation(description:"Persisted command dispatched")
        SlashProtocol.holdExecute = true;SlashProtocol.onExecute = { started.fulfill() }
        let task = Task { try await model.executeSlashCommand(request,command:command,message:"/jitsi") }
        await fulfillment(of:[started],timeout:2)
        let file = directory.appendingPathComponent(scope + ".json"),saved = try Data(contentsOf:file)
        XCTAssertEqual(try ChatSlashActionJournal(directory:directory).activate(scope:scope).count,1)
        try Data("invalid synthetic retirement".utf8).write(to:file)
        SlashProtocol.heldExecute?.finish(["success":true,"data":["message":"Synthetic acknowledgement"]])
        let acknowledgement = try await task.value
        XCTAssertEqual(acknowledgement.message,"Synthetic acknowledgement")
        XCTAssertTrue(model.slashRecoveryError?.contains("acknowledged") == true)
        XCTAssertEqual(model.draft,"");XCTAssertEqual(model.pendingSlashInvocations.count,1)
        do { _ = try await model.executeSlashCommand(request,command:command,message:"/jitsi");XCTFail("Uncertain record replayed") } catch { }
        XCTAssertEqual(SlashProtocol.executes,1)
        try saved.write(to:file);try model.refreshSlashRecovery(request)
        try model.acknowledgeSlashOutcome(XCTUnwrap(model.pendingSlashInvocations.values.first),request:request)
        XCTAssertEqual(SlashProtocol.executes,1);XCTAssertTrue(model.uncertainSlashInvocations.isEmpty)
    }
    func testActualConnectRestoresOwnAccountCommandReceiptAndSignOutKeepsItOnDisk() async throws {
        let directory = try recoveryFolder()
        func connected() async throws -> NativeChatPreviewModel {
            let api = try await api()
            let model = NativeChatPreviewModel(restoreNotificationPreference:false,makeClient:{ _ in api },slashActionJournal:.init(directory:directory))
            await model.connect(using:.init(session:.init(baseURL:URL(string:"https://slash.invalid")!,sid:"synthetic",synoToken:"synthetic"),username:"synthetic",importedFromOfficialApp:false))
            XCTAssertTrue(model.connected);model.liveStatus = .live;model.selection = 93
            addTeardownBlock { @MainActor in model.signOutLocally() }
            return model
        }
        let first = try await connected(),(request,command) = try await invocation(first)
        SlashProtocol.loseReply = true
        do { _ = try await first.executeSlashCommand(request,command:command,message:"/jitsi");XCTFail("Lost reply") } catch { }
        XCTAssertEqual(first.pendingSlashInvocations.count,1);first.signOutLocally()
        let second = try await connected()
        XCTAssertEqual(second.pendingSlashInvocations.count,1);XCTAssertNil(second.slashRecoveryError)
        XCTAssertEqual(SlashProtocol.executes,1)
    }
    func testUnresponsiveIntegrationIsNamedAndItsResultStaysUnknown() async throws {
        let model = try await model(), (request, command) = try await invocation(model)
        SlashProtocol.refusal = 701
        do { _ = try await model.executeSlashCommand(request, command: command, message: "/jitsi"); XCTFail("Accepted a failed command") }
        catch let failure as ChatSlashFailure {
            XCTAssertTrue(failure.uncertain)
            XCTAssertTrue(failure.message.contains("server did not respond"), failure.message)
        }
        XCTAssertEqual(model.pendingSlashInvocations.count, 1)
        XCTAssertEqual(SlashProtocol.executes, 1)
    }
    func testNicknameIsDiscoveredButCannotBypassTheProfileEditor() async throws {
        let model = try await model(); model.draft = "/nickname Synthetic"
        await model.send(); let request = try XCTUnwrap(model.slashCommandRequest), command = try XCTUnwrap(request.commands.first { $0.name == "nickname" })
        do { _ = try await model.executeSlashCommand(request, command: command, message: model.draft); XCTFail("Profile editor bypassed") } catch { }
        XCTAssertEqual(SlashProtocol.executes, 0); XCTAssertEqual(SlashProtocol.profileWrites, 0)
        model.finishSlashNickname(request); XCTAssertEqual(model.draft, ""); XCTAssertNil(model.slashCommandRequest)
    }
    func testMyPhotoOpensTheEditorWithoutRunningAnIntegrationOrPosting() async throws {
        let model = try await model(); model.draft = "/myphoto"
        await model.send()
        let request = try XCTUnwrap(model.slashCommandRequest), command = try XCTUnwrap(request.commands.first { $0.name == "myphoto" })
        XCTAssertEqual(command.kind, .photo)
        do { _ = try await model.executeSlashCommand(request, command: command, message: "/myphoto"); XCTFail("Photo editor bypassed") } catch { }
        XCTAssertEqual(request.editor, .photo)
        XCTAssertEqual(model.draft, ""); XCTAssertEqual(model.slashCommandRequest?.id, request.id, "The editor stays open")
        model.dismissSlashCommands()
        model.draft = "Later text"; model.beginSlashPhoto(request)
        XCTAssertEqual(model.draft, "Later text")
        XCTAssertEqual(SlashProtocol.executes, 0); XCTAssertEqual(SlashProtocol.postCreates, 0); XCTAssertEqual(SlashProtocol.profileWrites, 0)
    }
}

private final class SlashProtocol: URLProtocol {
    static var endpoint = "https://configured.invalid/secret-token", disabled = false
    static var responseMessage = "Synthetic local response"
    static var members: [Int64] = [10, 6], channel: [String: Any] = [:]
    static var executes = 0, postCreates = 0, profileWrites = 0
    static var refusal: Int?
    static var loseReply = false, holdUsers = false, holdExecute = false
    static var lastExecute: [String: String]?, heldUsers: SlashProtocol?, heldExecute: SlashProtocol?
    static var onUsers: (() -> Void)?, onExecute: (() -> Void)?
    static var users: [[String: Any]] { [["user_id": 10, "username": "synthetic", "nickname": "Synthetic Peter", "type": "human", "human_type": "dsm"], ["user_id": 6, "username": "other", "nickname": "Other Peter", "type": "human", "human_type": "dsm"], ["user_id": 3, "nickname": "Jitsi", "type": "bot", "bot_type": "slash", "is_disabled": disabled, "slash_props": ["cmd": "jitsi", "description": "webhook_builtin:desc_conference_jitsi", "usage": "", "url": endpoint]]] }
    static func reset() { responseMessage = "Synthetic local response"; endpoint = "https://configured.invalid/secret-token"; disabled = false; members = [10, 6]; channel = ["channel_id": 93, "name": "Peter", "type": "anonymous", "encrypted": false, "unread": 0, "is_joined": true]; executes = 0; postCreates = 0; profileWrites = 0; refusal = nil; loseReply = false; holdUsers = false; holdExecute = false; lastExecute = nil; heldUsers = nil; heldExecute = nil; onUsers = nil; onExecute = nil }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let api = request.url!.lastPathComponent
        if api == "SYNO.API.Info" { let names = ["SYNO.Chat.User", "SYNO.Chat.Channel", "SYNO.Chat.Channel.Member", "SYNO.Chat.Webhook.Slash", "SYNO.Chat.Post"]; finish(["success": true, "data": Dictionary(uniqueKeysWithValues: names.map { ($0, ["path": "entry.cgi", "minVersion": 1, "maxVersion": 5, "requestFormat": "JSON"] as [String: Any]) })]); return }
        var data = request.httpBody ?? Data()
        if data.isEmpty, let stream = request.httpBodyStream { stream.open(); defer { stream.close() }; var buffer = [UInt8](repeating: 0, count: 2048); while stream.hasBytesAvailable { let n = stream.read(&buffer, maxLength: buffer.count); if n <= 0 { break }; data.append(contentsOf: buffer.prefix(n)) } }
        var q = URLComponents(); q.percentEncodedQuery = String(decoding: data, as: UTF8.self)
        let fields = Dictionary((q.queryItems ?? []).map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { _, last in last })
        if api == "SYNO.Chat.User" {
            if fields["method"] == "set" { Self.profileWrites += 1; finish(["success": true]); return }
            if Self.holdUsers { Self.heldUsers = self; Self.onUsers?(); return }
            finish(["success": true, "data": ["users": Self.users]]); return
        }
        if api == "SYNO.Chat.Channel" { if fields["method"] == "list" { finish(["success": true, "data": ["channels": [Self.channel]]]) } else { finish(["success": true]) }; return }
        if api == "SYNO.Chat.Channel.Member" { finish(["success": true, "data": ["user_ids": Self.members]]); return }
        if api == "SYNO.Chat.Post" { if fields["method"] == "create" { Self.postCreates += 1 }; finish(["success": true, "data": ["posts": []]]); return }
        if api == "SYNO.Chat.Webhook.Slash" {
            Self.executes += 1; Self.lastExecute = fields
            if Self.holdExecute { Self.heldExecute = self; Self.onExecute?(); return }
            if Self.loseReply { client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost)); return }
            if let refusal = Self.refusal { finish(["success": false, "error": ["code": refusal]]); return }
            finish(["success": true, "data": ["message": Self.responseMessage]]); return
        }
        finish(["success": false, "error": ["code": 102]])
    }
    func finish(_ value: [String: Any]) { let data = try! JSONSerialization.data(withJSONObject: value); client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, cacheStoragePolicy: .notAllowed); client?.urlProtocol(self, didLoad: data); client?.urlProtocolDidFinishLoading(self) }
    override func stopLoading() { }
}
