#if DEBUG
import AppKit
import XCTest
@testable import SynologyChatNative

@MainActor final class NativeMessageKeyboardMenuTests: XCTestCase {
    private func invoke(_ item: NSMenuItem) throws {
        let action = try XCTUnwrap(item.action)
        XCTAssertTrue(NSApplication.shared.sendAction(action, to: item.target, from: item))
    }

    func testRenderedExcerptUsesLinkLabelsAndPreservesLiteralCode() {
        XCTAssertEqual(NativeMessageCommands.excerpt(">>>\n> <https://example.test|Café 👋> then *review*\nExtra", mentions: [:]), "Café 👋 then review")
        XCTAssertEqual(NativeMessageCommands.excerpt("```\n*literal*  value\n```", mentions: [:]), "*literal* value")
        XCTAssertEqual(NativeMessageCommands.excerpt(String(repeating: "😀", count: 81), mentions: [:]), String(repeating: "😀", count: 79) + "…")
    }

    func testMenuResolvesCurrentCommandsAndExactLinksAtActivation() throws {
        let link = NativeInlineLink(label: "Review", destination: URL(string: "https://example.test/old")!)
        let replacement = NativeInlineLink(label: "Review", destination: URL(string: "https://example.test/new")!)
        var calls: [String] = []
        func content(link: NativeInlineLink, enabled: Bool, version: String) -> NativeMessageCommands {
            .init(links: [link], openLink: { calls.append($0.destination.lastPathComponent) },
                  commands: [.init(title: "Copy message", enabled: enabled) { calls.append(version) }])
        }
        var current: NativeMessageCommands? = content(link: link, enabled: true, version: "first")
        let menu = try XCTUnwrap(current).keyboardMenu { current }
        let oldLink = try XCTUnwrap(menu.items.first?.submenu?.items.first)
        let command = try XCTUnwrap(menu.items.last)
        try invoke(oldLink)
        current = content(link: replacement, enabled: false, version: "disabled")
        try invoke(oldLink)
        try invoke(command)
        current = content(link: replacement, enabled: true, version: "fresh")
        try invoke(command)
        current = nil
        try invoke(command)
        XCTAssertEqual(calls, ["old", "fresh"])
    }

    func testCopyLinkOffersEachWebAddressOnceAndChecksTheMessageAgain() throws {
        func link(_ label: String, _ address: String) -> NativeInlineLink { .init(label: label, destination: URL(string: address)!) }
        let first = link("https://example.test/a", "https://example.test/a"), named = link("The plan", "https://example.test/plan")
        let other = [first, link("again", "https://example.test/a"), link("#tag", "synology-chat-hashtag://browse?tag=tag"),
                     link("session", "https://example.test/x?_sid=secret")]
        var copied: [String] = []
        func content(_ links: [NativeInlineLink]) -> NativeMessageCommands {
            .init(links: links, openLink: { _ in XCTFail("Copying must not open a link") }, commands: [], copyLink: { copied.append($0.absoluteString) })
        }
        var current: NativeMessageCommands? = content(other)
        let single = try XCTUnwrap(content(other).keyboardMenu { current }.item(withTitle: "Copy link"))
        XCTAssertNil(single.submenu)
        try invoke(single)
        current = content(other + [named])
        let several = try XCTUnwrap(content(other + [named]).keyboardMenu { current }.item(withTitle: "Copy link")?.submenu)
        XCTAssertEqual(several.items.map(\.title), ["https://example.test/a", "The plan · https://example.test/plan"])
        try invoke(several.items[1])
        current = content([first])
        try invoke(several.items[1])
        current = nil
        try invoke(several.items[0])
        XCTAssertEqual(copied, ["https://example.test/a", "https://example.test/plan"])
        XCTAssertNil(content([other[2]]).keyboardMenu { nil }.item(withTitle: "Copy link"))
    }

    private func host(_ model: NativeChatPreviewModel, inThread: Bool = false) async -> NativeVirtualTimeline.Coordinator {
        let view = NativeVirtualTimeline(model: model, onBottomChanged: { _ in }, inThread: inThread)
        let coordinator = view.makeCoordinator()
        let scroll = view.makeTimelineView(coordinator: coordinator)
        XCTAssertNil(scroll.toolTip, "The keyboard hint must not appear under the pointer"); XCTAssertFalse((scroll.accessibilityHelp() ?? "").isEmpty)
        let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 780, height: 1000), styleMask: [], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = scroll
        addTeardownBlock { @MainActor in coordinator.detach(); window.contentView = nil; window.close() }
        coordinator.update(view)
        for _ in 0..<12 {
            window.contentView?.layoutSubtreeIfNeeded()
            await Task.yield()
        }
        return coordinator
    }

    func testNativeReaderMenusUseVisibleRowsAndRejectOldScope() async throws {
        let model = try await NativeTimelineChecks.makeModel()
        defer { model.signOutLocally() }
        let coordinator = await host(model)
        let menu = try XCTUnwrap(coordinator.visibleMessageMenu())
        let own = try XCTUnwrap(menu.items.first { $0.title.contains("Agreed.") }?.submenu)
        let edit = try XCTUnwrap(own.item(withTitle: "Edit message"))
        XCTAssertTrue(edit.isEnabled)
        let other = try XCTUnwrap(menu.items.first { $0.title.contains("Application-link review") })
        XCTAssertTrue(other.title.contains("Review synthetic LINE link"))
        XCTAssertFalse(other.title.contains("line://"))
        XCTAssertNil(other.submenu?.item(withTitle: "Edit message"))
        XCTAssertEqual(other.submenu?.item(withTitle: "Open link")?.submenu?.items.first?.title, "Review synthetic LINE link")

        try invoke(edit)
        XCTAssertTrue(model.isEditingMessage)
        model.endMessageEditing(owner: try XCTUnwrap(model.activeMessageEditor))
        let originalPosts = model.posts
        let index = try XCTUnwrap(model.posts.firstIndex { $0.id == 1003 })
        let original = model.posts.remove(at: index)
        try invoke(edit)
        XCTAssertFalse(model.isEditingMessage, "A removed post must be rejected before the next layout.")
        let changed = try JSONSerialization.data(withJSONObject: [
            "post_id": original.id, "creator_id": original.creator_id, "channel_id": original.channel_id,
            "type": original.type, "create_at": original.create_at, "message": "Updated on another client."
        ])
        model.posts.insert(try JSONDecoder().decode(ChatPost.self, from: changed), at: index)
        try invoke(edit)
        XCTAssertFalse(model.isEditingMessage, "A replaced post must be rejected before the next layout.")
        model.posts = originalPosts
        model.selection = nil
        try invoke(edit)
        XCTAssertFalse(model.isEditingMessage)
        XCTAssertNil(coordinator.visibleMessageMenu())
        XCTAssertEqual(model.drafts[23], "Unsent synthetic draft — keep this while checking the timeline.")
    }

    func testAttachmentMenusOpenTheMatchingViewerAndRejectRemovedFiles() async throws {
        let model = try await NativeTimelineChecks.makeModel(actions: true)
        defer { model.signOutLocally() }
        let image = try XCTUnwrap(model.posts.first { $0.file_props?.is_image == true })
        func file(_ id: Int, _ name: String, snippet: Bool = false) throws -> ChatPost {
            let data = try JSONSerialization.data(withJSONObject: [
                "post_id": id, "channel_id": image.channel_id, "creator_id": image.creator_id,
                "type": "file", "message": name, "create_at": image.create_at + Double(id),
                "file_props": ["name": name, "size": 32, "is_snippet": snippet]
            ])
            return try JSONDecoder().decode(ChatPost.self, from: data)
        }
        let pdf = try file(1201, "Review.pdf")
        let snippet = try file(1202, "Example.swift", snippet: true)
        let unsupported = try file(1203, "Archive.unknownformat")
        model.posts = [image, pdf, snippet, unsupported]
        let coordinator = await host(model)
        let menu = try XCTUnwrap(coordinator.visibleMessageMenu())
        func actions(_ post: ChatPost) throws -> NSMenu {
            try XCTUnwrap(menu.items.first { $0.title.contains(post.message) }?.submenu)
        }
        let openImage = try XCTUnwrap(try actions(image).item(withTitle: "Open image"))
        let previewPDF = try XCTUnwrap(try actions(pdf).item(withTitle: "Preview attachment"))
        let openSnippet = try XCTUnwrap(try actions(snippet).item(withTitle: "Open full snippet"))
        XCTAssertNil(try actions(unsupported).item(withTitle: "Preview attachment"))
        for post in [image, pdf, snippet, unsupported] {
            XCTAssertEqual(try actions(post).item(withTitle: "Save attachment")?.isEnabled, true)
        }
        let savePDF = try XCTUnwrap(try actions(pdf).item(withTitle: "Save attachment"))
        try invoke(openImage)
        XCTAssertEqual(model.imageViewerPost?.id, image.id)
        model.closeImageViewer()
        try invoke(previewPDF)
        XCTAssertEqual(model.documentPreviewPost?.id, pdf.id)
        model.closeDocumentPreview()
        try invoke(openSnippet)
        XCTAssertEqual(model.documentPreviewPost?.id, snippet.id)
        model.closeDocumentPreview()
        model.posts.removeAll { $0.id == pdf.id }
        try invoke(previewPDF)
        try invoke(savePDF)
        await Task.yield()
        XCTAssertTrue(model.downloadHistory.isEmpty)
        XCTAssertNil(model.documentPreviewPost)
    }

    func testPollAttachmentMenuOffersActionsForTheCurrentFile() async throws {
        let model = try await NativeTimelineChecks.makeModel(actions: true)
        defer { model.signOutLocally() }
        func poll(_ name: String?, fileID: Int) throws -> ChatPost {
            var row: [String: Any] = ["post_id": 1201, "channel_id": 23, "creator_id": 10, "type": "vote",
                                      "message": "Poll artwork", "create_at": 100, "update_at": 100 + fileID]
            if let name {
                row["file_props"] = ["name": name, "id": fileID, "size": 128, "is_image": name.hasSuffix(".png")]
            }
            return try JSONDecoder().decode(ChatPost.self, from: JSONSerialization.data(withJSONObject: row))
        }
        func actions(for post: ChatPost) async throws -> NSMenu {
            model.posts = [post]
            let coordinator = await host(model)
            return try XCTUnwrap(coordinator.visibleMessageMenu()?.items.first?.submenu)
        }
        let photo = try poll("Artwork.png", fileID: 1)
        let menu = try await actions(for: photo)
        let open = try XCTUnwrap(menu.item(withTitle: "Open image"))
        let save = try XCTUnwrap(menu.item(withTitle: "Save attachment"))
        XCTAssertTrue(save.isEnabled)
        try invoke(open)
        XCTAssertEqual(model.imageViewerPost?.id, photo.id)
        XCTAssertEqual(model.imageViewerCount, 1)
        model.closeImageViewer()

        let pdf = try poll("Review.pdf", fileID: 2)
        let documents = try await actions(for: pdf)
        XCTAssertNil(documents.item(withTitle: "Open image"))
        try invoke(try XCTUnwrap(documents.item(withTitle: "Preview attachment")))
        XCTAssertEqual(model.documentPreviewPost?.file_props?.name, "Review.pdf")
        try invoke(open)
        try invoke(save)
        model.openPollImage(photo)
        XCTAssertEqual(model.documentPreviewPost?.file_props?.name, "Review.pdf")
        XCTAssertNil(model.imageViewerPost)
        XCTAssertTrue(model.downloadHistory.isEmpty)
        model.closeDocumentPreview()

        let unknown = try await actions(for: poll("Review.unknownformat", fileID: 3))
        XCTAssertNil(unknown.item(withTitle: "Preview attachment"))
        XCTAssertEqual(unknown.item(withTitle: "Save attachment")?.isEnabled, true)
        let plain = try await actions(for: poll(nil, fileID: 4))
        XCTAssertNil(plain.item(withTitle: "Save attachment"))
    }

    func testRetainedCancelMenuCannotCancelTheNextSaveOfTheSameFile() async throws {
        let model = try await NativeTimelineChecks.makeModel(actions: true)
        defer { model.signOutLocally() }
        let photo = try XCTUnwrap(model.posts.first { $0.file_props?.is_image == true })
        model.posts = [photo]
        let coordinator = await host(model)
        var oldCancel: NSMenuItem?
        for attempt in 1...2 {
            let choosing = expectation(description: "Choosing a destination for save \(attempt)")
            var finish: CheckedContinuation<URL?, Never>?
            let save = Task {
                await model.saveAttachment(photo, chooseDestination: { _ in
                    await withCheckedContinuation { finish = $0; choosing.fulfill() }
                })
            }
            await fulfillment(of: [choosing], timeout: 3)
            defer { finish?.resume(returning: nil) }
            let menu = try XCTUnwrap(coordinator.visibleMessageMenu()?.items.first?.submenu)
            XCTAssertNil(menu.item(withTitle: "Save attachment"))
            let cancel = try XCTUnwrap(menu.item(withTitle: "Cancel save"))
            if let oldCancel {
                try invoke(oldCancel)
                XCTAssertEqual(model.downloadHistory.first?.state, .choosing)
            }
            try invoke(cancel)
            XCTAssertEqual(model.downloadHistory.first?.state, .cancelled)
            finish?.resume(returning: nil)
            finish = nil
            await save.value
            oldCancel = cancel
        }
        XCTAssertEqual(model.downloadHistory.count, 2)
    }

    func testReminderMenuOffersOriginalAndRechecksDeletedThreadBeforeDispatch() async throws {
        let model = try await NativeTimelineChecks.makeModel()
        defer { model.signOutLocally() }
        let copy = try JSONDecoder().decode(ChatPost.self, from: Data(#"{"post_id":9001,"channel_id":23,"creator_id":20,"message":"Saved excerpt","type":"normal","create_at":2000,"props":{"forward":{"type":"reminder","origin_channel_id":24,"origin_post_id":301,"origin_thread_id":300,"origin_user_id":10}}}"#.utf8))
        model.posts = [copy]
        let coordinator = await host(model)
        let menu = try XCTUnwrap(coordinator.visibleMessageMenu())
        let row = try XCTUnwrap(menu.items.first { $0.title.contains(copy.message) }?.submenu)
        let open = try XCTUnwrap(row.item(withTitle: "Open original message"))
        XCTAssertTrue(open.isEnabled)
        XCTAssertNil(row.item(withTitle: "Reply in thread"))
        XCTAssertNil(row.item(withTitle: "Add reaction…"))
        XCTAssertNil(row.item(withTitle: "Toggle 👍 reaction"))
        model.handleLiveEvent(.init(name: "client.post.delete", payload: .object(["channel_id":.integer(24), "post_id":.integer(300)])))
        try invoke(open)
        XCTAssertEqual(model.selection, 23)
        XCTAssertEqual(model.posts.first?.message, "Saved excerpt")
    }

    func testCopyMessageUsesCurrentTextAndPreservesTheClipboardWhenTheSourceIsGone() async throws {
        let model = try await NativeTimelineChecks.makeModel()
        defer { model.signOutLocally() }
        let account = model.accountGeneration
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        func message(_ text: String, deleted: Bool = false) throws -> ChatPost {
            let fields: [String: Any] = ["post_id": 9005, "channel_id": 23, "creator_id": 10,
                                         "type": "normal", "message": text, "create_at": 2000,
                                         "delete_at": deleted ? 3000 : 0]
            return try JSONDecoder().decode(ChatPost.self, from: JSONSerialization.data(withJSONObject: fields))
        }
        let displayed = try message("Original")
        let revised = "*Revised*  👋\r\n  Second line"
        model.posts = [try message(revised)]
        model.copyMessage(displayed, account: account, to: board)
        XCTAssertEqual(board.string(forType: .string), revised)
        let change = board.changeCount
        model.copyMessage(displayed, account: account + 1, to: board)
        XCTAssertEqual(board.changeCount, change)
        for current in [try message(""), try message("Removed", deleted: true), nil] {
            model.posts = [current].compactMap { $0 }
            model.copyMessage(displayed, account: account, to: board)
            XCTAssertEqual(board.changeCount, change)
        }
    }

    func testCopyReplyRequiresItsOpenThreadAndReadableParent() async throws {
        let model = try await NativeTimelineChecks.makeModel()
        defer { model.signOutLocally() }
        let root = try XCTUnwrap(model.posts.first { $0.id == 1003 })
        await model.openThread(root)
        let reply = try XCTUnwrap(model.replies.first { !$0.message.isEmpty })
        XCTAssertEqual(model.copyableMessageText(for: reply), reply.message)
        let deletedRoot = #"{"post_id":1003,"channel_id":23,"creator_id":10,"type":"normal","message":"","create_at":2000,"delete_at":3000}"#
        model.threadRoot = try JSONDecoder().decode(ChatPost.self, from: Data(deletedRoot.utf8))
        XCTAssertNil(model.copyableMessageText(for: reply))
        model.threadRoot = root
        model.handleLiveEvent(.init(name: "client.post.delete", payload: .object([
            "channel_id": .integer(root.channel_id), "post_id": .integer(root.id)
        ])))
        XCTAssertNil(model.copyableMessageText(for: reply))
        model.closeThread()
        XCTAssertNil(model.copyableMessageText(for: reply))
    }

    func testMessageChooserUsesVisibleBotCardTextAndLiteralAttachmentNames() async throws {
        let model = try await NativeTimelineChecks.makeModel()
        defer { model.signOutLocally() }
        func menuTitle(_ json: String) async throws -> String {
            model.posts = [try JSONDecoder().decode(ChatPost.self, from: Data(json.utf8))]
            let coordinator = await host(model)
            return try XCTUnwrap(coordinator.visibleMessageMenu()?.items.first?.title)
        }

        let card = #"{"post_id":9005,"channel_id":23,"creator_id":10,"type":"normal","message":"","create_at":2000,"props":{"attachments":[{"text":"*Shipment* received","actions":[{"text":"View details","value":"callback-private"}]}]}}"#
        let cardTitle = try await menuTitle(card)
        XCTAssertTrue(cardTitle.hasSuffix("Shipment received"))
        XCTAssertFalse(cardTitle.contains("callback-private"))
        let button = #"{"post_id":9006,"channel_id":23,"creator_id":10,"type":"normal","message":"","create_at":2000,"props":{"attachments":[{"actions":[{"type":"button","text":"Inspect *A*","value":"callback-private"}]}]}}"#
        let buttonTitle = try await menuTitle(button)
        XCTAssertTrue(buttonTitle.hasSuffix("Inspect *A*"))
        XCTAssertFalse(buttonTitle.contains("callback-private"))
        let unavailable = card.replacingOccurrences(of: #""props":{"attachments""#, with: #""props":{"encrypted":true,"attachments""#)
        let unavailableTitle = try await menuTitle(unavailable)
        XCTAssertFalse(unavailableTitle.contains("Shipment"))
        let file = #"{"post_id":9007,"channel_id":23,"creator_id":10,"type":"file","message":"  ","create_at":2000,"file_props":{"name":"Report_*Q3*.pdf"}}"#
        let fileTitle = try await menuTitle(file)
        XCTAssertTrue(fileTitle.hasSuffix("Report_*Q3*.pdf"))
    }

    func testPhotoWithoutCaptionDisablesCopyMessageInTheNativeReader() async throws {
        let model = try await NativeTimelineChecks.makeModel()
        defer { model.signOutLocally() }
        let json = #"{"post_id":9005,"channel_id":23,"creator_id":10,"type":"file","message":"","create_at":2000,"file_props":{"name":"photo.png","is_image":true}}"#
        model.posts = [try JSONDecoder().decode(ChatPost.self, from: Data(json.utf8))]
        let coordinator = await host(model)
        let rowMenu = try XCTUnwrap(coordinator.visibleMessageMenu()?.items.first?.submenu)
        XCTAssertFalse(try XCTUnwrap(rowMenu.item(withTitle: "Copy message")).isEnabled)
        XCTAssertTrue(try XCTUnwrap(rowMenu.item(withTitle: "Open image")).isEnabled)
    }

    func testReplyNoticeMenuOpensTheReferencedReplyAndKeepsMainDraft() async throws {
        let model = try await NativeTimelineChecks.makeModel()
        defer { model.signOutLocally() }
        let wire = #"{"post_id":9002,"channel_id":23,"creator_id":10,"message":"","type":"system","create_at":2000,"system_props":{"event":"comment.create","trigger_user_id":10,"post_id":1101,"thread_id":1003}}"#
        let notice = try JSONDecoder().decode(ChatPost.self, from: Data(wire.utf8))
        model.posts = [notice]
        let coordinator = await host(model)
        XCTAssertTrue(model.replies.isEmpty)
        for _ in 0..<60 {
            if coordinator.visibleMessageMenu()?.items.first?.title.contains("smaller decisions") == true { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let item = try XCTUnwrap(coordinator.visibleMessageMenu()?.items.first)
        XCTAssertTrue(item.title.hasPrefix("Thread reply"))
        XCTAssertTrue(item.title.contains("smaller decisions"), "The chooser should include the reply shown inside the notice before its thread opens")
        let menu = try XCTUnwrap(item.submenu)
        XCTAssertNil(menu.item(withTitle: "Reply in thread"))
        XCTAssertNil(menu.item(withTitle: "View author profile…"))
        XCTAssertNotNil(menu.item(withTitle: "Copy message"))
        try invoke(try XCTUnwrap(menu.item(withTitle: "Show reply in thread")))
        for _ in 0..<100 where !model.replies.contains(where: { $0.id == 1101 }) {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(model.threadRoot?.id, 1003)
        XCTAssertTrue(model.threadViewingContext)
        XCTAssertTrue(model.replies.contains { $0.id == 1101 })
        XCTAssertEqual(model.posts.map(\.id), [notice.id])
        XCTAssertEqual(model.drafts[23], "Unsent synthetic draft — keep this while checking the timeline.")
        model.closeThread()
        model.handleLiveEvent(.init(name: "client.post.delete", payload: .object([
            "channel_id": .integer(23), "post_id": .integer(1101), "thread_id": .integer(1003)
        ])))
        let afterDeletion = try XCTUnwrap(coordinator.visibleMessageMenu()?.items.first)
        XCTAssertFalse(afterDeletion.title.contains("smaller decisions"))
    }

    func testThreadMenuIncludesRootAndRepliesAndRejectsActionsAfterClosing() async throws {
        let model = try await NativeTimelineChecks.makeModel()
        defer { model.signOutLocally() }
        let root = try XCTUnwrap(model.posts.first { $0.id == 1003 })
        await model.openThread(root)
        let coordinator = await host(model, inThread: true)
        let menu = try XCTUnwrap(coordinator.visibleMessageMenu())
        let rootActions = try XCTUnwrap(menu.items.first { $0.title.contains("Agreed.") }?.submenu)
        XCTAssertNil(rootActions.item(withTitle: "Reply in thread"))
        let replyActions = try XCTUnwrap(menu.items.first { $0.title.contains("main draft") }?.submenu)
        let edit = try XCTUnwrap(replyActions.item(withTitle: "Edit message"))
        XCTAssertTrue(edit.isEnabled)
        model.closeThread()
        try invoke(edit)
        XCTAssertFalse(model.isEditingMessage)
        XCTAssertNil(coordinator.visibleMessageMenu())
        XCTAssertEqual(model.threadDrafts[root.id], "Unsent synthetic thread reply — retained.")
    }
}
#endif
