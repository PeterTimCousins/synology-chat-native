import AppKit
import SwiftUI
import XCTest
@testable import SynologyChatNative

@MainActor final class NativeUnfinishedWorkTests: XCTestCase {
    private var files: [URL] = []
    override func tearDown() async throws { for file in files { try? FileManager.default.removeItem(at: file) }; files = [] }

    private func file(_ name: String) throws -> URL {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + "-" + name)
        try Data("Synthetic file".utf8).write(to: file)
        files.append(file)
        return file
    }
    private func connected(_ server: SessionTestServer) async throws -> NativeChatPreviewModel {
        server.posts = [23: [SessionTestServer.post(231, in: 23), SessionTestServer.post(230, in: 23, replies: 1)], 24: [SessionTestServer.post(240, in: 24)]]
        let model = server.model()
        await server.connect(model)
        try await server.wait("live") { model.liveStatus == .live }
        model.selection = 23; model.loadSelection(); await model.historyTask?.value
        return model
    }
    private func click(_ model: NativeChatPreviewModel, channel: Int = 24, post: Int = 240, thread: Int? = nil) throws {
        let scope = try XCTUnwrap(model.notificationRouting.activeScope)
        var info = ["nativeAccountScope": scope, "nativeChannelID": "\(channel)", "nativePostID": "\(post)"]
        info["nativeThreadID"] = thread.map(String.init)
        model.receiveNotification(try XCTUnwrap(ChatNotificationDestination(userInfo: info)))
    }

    func testNotificationWaitsForAFileReviewAndOpensWhenItCloses() async throws {
        let server = SessionTestServer(), model = try await connected(server)
        defer { model.signOutLocally() }
        model.stageAttachments([try file("a.txt"), try file("b.txt")])
        let batch = try XCTUnwrap(model.attachmentBatch)
        batch.caption(batch.items[1].id, text: "Typed caption")
        XCTAssertNil(model.waitingNotificationNotice)
        try click(model)
        XCTAssertFalse(model.openPendingNotification())
        XCTAssertFalse(model.navigateToMessage(channelID: 24, postID: 240), "A conversation link must not discard the files either")
        model.resyncAfterConnection()
        try await server.settle()
        XCTAssertTrue(model.attachmentBatch === batch); XCTAssertEqual(model.selection, 23)
        XCTAssertEqual(batch.items[1].caption, "Typed caption")
        XCTAssertEqual(model.waitingNotificationNotice, "A notification is waiting. Send or close these files to open it.")
        model.dismissAttachmentBatch()
        try await server.wait("destination") { model.selection == 24 }
        XCTAssertNil(model.waitingNotificationNotice); XCTAssertNil(model.notificationRouting.pending)
    }

    func testThreadNotificationInTheSameConversationAlsoWaits() async throws {
        let server = SessionTestServer(), model = try await connected(server)
        defer { model.signOutLocally() }
        model.stageAttachments([try file("a.txt")])
        try click(model, channel: 23, post: 235, thread: 230)
        try await server.settle()
        XCTAssertNotNil(model.attachmentBatch); XCTAssertNil(model.threadRoot)
        XCTAssertNotNil(model.waitingNotificationNotice)
    }

    func testPastedSnippetWaitsButSavedDraftsDoNot() async throws {
        let server = SessionTestServer(), model = try await connected(server)
        defer { model.signOutLocally() }
        model.reviewPastedText("let pasted = true\n", inThread: false)
        let pasted = try XCTUnwrap(model.pastedSnippet)
        try click(model)
        try await server.settle()
        XCTAssertEqual(model.pastedSnippet?.id, pasted.id); XCTAssertEqual(model.selection, 23)
        model.pastedSnippet = nil
        try await server.wait("destination") { model.selection == 24 }

        model.selectConversation(23)
        model.snippetDrafts["23:0"] = .init(content: "kept"); model.pollDrafts[23] = ChatPollDraft()
        model.retainScheduleDraft(.init(message: "kept"), channelID: 23, entry: .independent)
        try click(model)
        XCTAssertEqual(model.selection, 24, "New drafts are kept, so nothing has to wait")
        XCTAssertEqual(model.snippetDrafts["23:0"]?.content, "kept")
    }

    func testEditorIsNotClosedWhenItsLastChangeIsUndone() async throws {
        let server = SessionTestServer(), model = try await connected(server)
        defer { model.signOutLocally() }
        let editor = UUID()
        model.setUnfinishedWork(.poll, owner: editor)
        model.setUnfinishedWork(nil, owner: editor)
        XCTAssertNil(model.unfinishedWork)
        model.setUnfinishedWork(.poll, owner: editor)
        try click(model)
        model.setUnfinishedWork(nil, owner: editor)
        try await server.settle()
        XCTAssertEqual(model.selection, 23)
        XCTAssertEqual(model.waitingNotificationNotice, "A notification is waiting. Close this to open it.")
        model.endUnfinishedWork(owner: editor)
        try await server.wait("destination") { model.selection == 24 }
    }

    func testWaitingNotificationEndsWithItsAccount() async throws {
        let server = SessionTestServer(), model = try await connected(server)
        model.setUnfinishedWork(.scheduledMessage, owner: UUID())
        try click(model)
        model.signOutLocally()
        XCTAssertNil(model.waitingNotificationNotice)
        XCTAssertNil(model.notificationRouting.pending)
    }

    private func mount<V: View>(_ view: V, _ size: NSSize) async throws -> (NSWindow, NSView) {
        let host = NSHostingView(rootView: view)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.alphaValue = 0; window.contentView = host; window.orderBack(nil)
        for _ in 0..<20 { host.layoutSubtreeIfNeeded(); try await Task.sleep(nanoseconds: 15_000_000) }
        return (window, host)
    }
    private func find<T: NSView>(_ type: T.Type, in view: NSView, where matches: @escaping (T) -> Bool = { _ in true }) -> T? {
        if let found = view as? T, matches(found) { return found }
        return view.subviews.lazy.compactMap { self.find(type, in: $0, where: matches) }.first
    }

    func testChangedScheduledMessageIsProtectedUntilItsEditorCloses() async throws {
        let server = SessionTestServer(), model = try await connected(server)
        defer { model.signOutLocally() }
        let job = ChatScheduledMessage(cronjob_id: 1, message: "Planned", send_at: Date().addingTimeInterval(7200).timeIntervalSince1970 * 1000)
        let (window, host) = try await mount(NativeScheduleComposer(model: model, channelID: 23, editing: job), NSSize(width: 700, height: 570))
        XCTAssertNil(model.unfinishedWork, "An unchanged editor has nothing to lose")
        let editor = try XCTUnwrap(find(NativeComposerText.ComposerTextView.self, in: host))
        window.makeFirstResponder(editor)
        editor.insertText("Changed ", replacementRange: NSRange(location: 0, length: 0))
        try await server.wait("change") { host.layoutSubtreeIfNeeded(); return model.unfinishedWork == .scheduledMessage }
        try click(model)
        try await server.settle()
        XCTAssertEqual(model.selection, 23)
        XCTAssertNotNil(model.waitingNotificationNotice)
        window.contentView = nil; window.close()
        try await server.wait("destination") { model.selection == 24 }
    }

    func testChangedPollIsProtected() async throws {
        let server = SessionTestServer(), model = try await connected(server)
        defer { model.signOutLocally() }
        let post = try JSONDecoder().decode(ChatPost.self, from: Data(#"{"post_id":231,"channel_id":23,"creator_id":10,"type":"vote","message":"Lunch?","thread_id":0,"create_at":231,"props":{"vote":{"state":"open","options":{"multiple":false,"anonymous":false,"add_option":false,"expire_at":0},"choices":[{"id":"a","text":"Yes","count":0,"voters":[]},{"id":"b","text":"No","count":0,"voters":[]}]}}}"#.utf8))
        let details = try XCTUnwrap(post.props?.vote.map { ChatPollDetails(post: post, poll: $0) })
        let (window, host) = try await mount(NativePollComposer(model: model, channelID: 23, editing: details), NSSize(width: 620, height: 740))
        defer { window.contentView = nil; window.close() }
        XCTAssertNil(model.unfinishedWork)
        let field = try XCTUnwrap(find(NativeComposerText.ComposerTextView.self, in: host) { $0.isEditable && $0.string == "Lunch?" })
        window.makeFirstResponder(field)
        field.insertText("Where is ", replacementRange: NSRange(location: 0, length: 0))
        try await server.wait("change") { host.layoutSubtreeIfNeeded(); return model.unfinishedWork == .poll }
    }

    func testChangedChannelDetailsAreProtected() async throws {
        let server = SessionTestServer()
        server.channels[1]["creator_id"] = 10
        server.acls = ["channel_set"]
        let model = try await connected(server)
        defer { model.signOutLocally() }
        let (window, host) = try await mount(NativeChannelDetailsView(model: model, channelID: 23), NSSize(width: 620, height: 570))
        var field: NSTextField?
        try await server.wait("details") {
            host.layoutSubtreeIfNeeded()
            field = find(NSTextField.self, in: host) { $0.isEditable && $0.stringValue == "Channel 23" }
            return field != nil
        }
        XCTAssertNil(model.unfinishedWork)
        window.makeFirstResponder(field)
        (field?.currentEditor() as? NSTextView)?.insertText("My ", replacementRange: NSRange(location: 0, length: 0))
        try await server.wait("change") { host.layoutSubtreeIfNeeded(); return model.unfinishedWork == .form }
        try click(model)
        try await server.settle()
        XCTAssertEqual(model.selection, 23)
        XCTAssertEqual(model.waitingNotificationNotice, "A notification is waiting. Finish or close this to open it.")
        window.contentView = nil; window.close()
        try await server.wait("destination") { model.selection == 24 }
    }

    func testTypedCommandIsProtected() async throws {
        let server = SessionTestServer(), model = try await connected(server)
        defer { model.signOutLocally() }
        let request = NativeSlashCommandRequest(channel: try XCTUnwrap(model.selectedChannel), rootID: nil, memberIDs: [10],
            commands: [.init(name: "help", description: "Help", usage: "/help", kind: .help, endpointFingerprint: nil)],
            initialText: "/help", originText: nil, accountGeneration: model.accountGeneration)
        let (window, host) = try await mount(NativeSlashCommandView(model: model, request: request), NSSize(width: 640, height: 560))
        XCTAssertNil(model.unfinishedWork, "Text that came from the message field is still there")
        let editor = try XCTUnwrap(find(NSTextView.self, in: host) { $0.isEditable && $0.string == "/help" })
        window.makeFirstResponder(editor)
        editor.insertText(" me", replacementRange: NSRange(location: 5, length: 0))
        try await server.wait("change") { host.layoutSubtreeIfNeeded(); return model.unfinishedWork == .form }
        try click(model)
        try await server.settle()
        XCTAssertEqual(model.selection, 23)
        window.contentView = nil; window.close()
        try await server.wait("destination") { model.selection == 24 }
    }

    func testAFormCanOpenAnotherConversationItself() async throws {
        let server = SessionTestServer(), model = try await connected(server)
        defer { model.signOutLocally() }
        let form = UUID()
        model.setUnfinishedWork(.form, owner: form)
        XCTAssertFalse(model.leaveUnfinishedWork(owner: form) { false })
        XCTAssertEqual(model.unfinishedWork, .form, "The form is still open")
        XCTAssertFalse(model.navigateToMessage(channelID: 24, postID: 240))
        XCTAssertTrue(model.leaveUnfinishedWork(owner: form) { model.navigateToMessage(channelID: 24, postID: 240) })
        XCTAssertNil(model.unfinishedWork); XCTAssertEqual(model.selection, 24)
        // Another open editor is still protected.
        let other = UUID()
        model.setUnfinishedWork(.form, owner: form); model.setUnfinishedWork(.poll, owner: other)
        XCTAssertFalse(model.leaveUnfinishedWork(owner: form) { model.navigateToMessage(channelID: 23, postID: 231) })
        XCTAssertEqual(model.unfinishedEditors, [form: .form, other: .poll])
    }

    func testLockingEncryptionDuringAnEditOpensTheWaitingNotification() async throws {
        let server = SessionTestServer(), model = try await connected(server)
        defer { model.signOutLocally() }
        model.beginMessageEditing(owner: UUID())
        try click(model)
        try await server.settle()
        XCTAssertEqual(model.selection, 23)
        XCTAssertEqual(model.waitingNotificationNotice, "A notification is waiting. Finish editing your message to open it.")
        model.lockEncryption()
        try await server.wait("destination") { model.selection == 24 }
        XCTAssertNil(model.waitingNotificationNotice)
    }

    #if DEBUG
    func testChosenForwardDestinationsAreProtected() async throws {
        let server = SessionTestServer(), model = try await connected(server)
        defer { model.signOutLocally() }
        let post = try XCTUnwrap(model.posts.first { $0.id == 231 })
        let snapshot = try await model.loadQuickSwitcher()
        let chosen = try XCTUnwrap(snapshot.entries.first { $0.channel?.id == 24 }).id
        for (selection, uncertain, expected) in [([], false, nil), ([chosen], false, .openEditor), ([chosen], true, .openEditor)] as [(Set<String>, Bool, NativeUnfinishedWork?)] {
            let view = NativeForwardMessageView.renderFixture(model: model, post: post, snapshot: snapshot, selection: selection, uncertain: uncertain)
            let (window, _) = try await mount(view, NSSize(width: 620, height: 650))
            XCTAssertEqual(model.unfinishedWork, expected)
            window.contentView = nil; window.close()
            try await server.wait("closed") { model.unfinishedWork == nil }
        }
    }

    func testChangedCalendarFormIsProtected() async throws {
        let server = SessionTestServer(), model = try await connected(server)
        defer { model.signOutLocally() }
        let post = try XCTUnwrap(model.posts.first { $0.id == 231 }), date = Date(timeIntervalSince1970: 1_894_701_600)
        let options = NativeCalendarSnapshot(calendars: [], timeZoneID: "Europe/London", accountGeneration: model.accountGeneration, channelID: 23, postID: 231)
        let draft = ChatCalendarDraft(calendarID: "", title: "Review", start: date, end: date.addingTimeInterval(3600), allDay: false, timeZoneID: "Europe/London")
        let detected = ChatDateLinks.Selection(date: date, allDay: false, text: "15 January 2030")
        for (email, expected) in [("", nil), ("a@synthetic.invalid", NativeUnfinishedWork.form)] {
            let (window, _) = try await mount(NativeCalendarEventView.fixture(model: model, post: post, detected: detected, options: options, draft: draft, reviewed: false, pendingEmail: email), NSSize(width: 560, height: 760))
            XCTAssertEqual(model.unfinishedWork, expected)
            window.contentView = nil; window.close()
            try await server.wait("closed") { model.unfinishedWork == nil }
        }
    }
    #endif

    #if DEBUG
    func testOpenSheetsShowTheWaitingNotification() async throws {
        let server = SessionTestServer(), model = try await connected(server)
        defer { model.signOutLocally() }
        let snippet = try JSONDecoder().decode(ChatPost.self, from: Data(#"{"post_id":231,"channel_id":23,"creator_id":10,"type":"file","message":"","thread_id":0,"create_at":231,"file_props":{"name":"Example.swift","ext":"swift","size":9,"is_snippet":true,"file_id":"f1"}}"#.utf8))
        model.stageAttachments([try file("Plan.txt"), try file("Budget.txt")])
        let batch = try XCTUnwrap(model.attachmentBatch)
        let quiet = try await renderEvidence(NativeAttachmentBatchView(model: model, batch: batch), name: "waiting-files-before", width: 660, height: 560)
        try click(model)
        let waiting = try await renderEvidence(NativeAttachmentBatchView(model: model, batch: batch), name: "waiting-files", width: 660, height: 560)
        XCTAssertNotEqual(quiet.representation(using: .png, properties: [:]), waiting.representation(using: .png, properties: [:]))
        _ = try await renderEvidence(try NativeSnippetComposer.renderFixture(model: model, post: snippet, original: .init(content: "let a = 1"), draft: .init(filename: "Example.swift", content: "let a = 2"), uncertain: false, failure: nil),
                                     name: "waiting-snippet", width: 900, height: 720)
        XCTAssertEqual(model.notificationRouting.pending?.channelID, 24, "Closing one editor leaves the other's files protected")
        XCTAssertNotNil(model.attachmentBatch)
        _ = try await renderEvidence(NativeScheduleComposer(model: model, channelID: 23), name: "waiting-schedule", width: 700, height: 570)
        _ = try await renderEvidence(NativePollComposer(model: model, channelID: 23), name: "waiting-poll", width: 620, height: 740)
    }
    #endif
}
