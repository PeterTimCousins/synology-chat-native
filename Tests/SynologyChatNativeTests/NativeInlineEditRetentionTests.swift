import AppKit
import SwiftUI
import XCTest
@testable import SynologyChatNative

@MainActor final class NativeInlineEditRetentionTests: XCTestCase {
    private final class KeyWindow: NSWindow { override var canBecomeKey: Bool { true }; override var canBecomeMain: Bool { true }; override var isKeyWindow: Bool { pretendsKey || super.isKeyWindow }; var pretendsKey = true }
    private typealias Scroll = NativeComposerText.SizingScroll
    private typealias Editor = NativeComposerText.ComposerTextView
    private func all<T: NSView>(_ type: T.Type, in view: NSView) -> [T] { ((view as? T).map { [$0] } ?? []) + view.subviews.flatMap { all(type, in: $0) } }
    private func settle(_ h: NSView, _ n: Int = 20) async throws { for _ in 0..<n { try await Task.sleep(nanoseconds: 15_000_000); h.layoutSubtreeIfNeeded() } }
    private func mount(_ view: some View, _ w: CGFloat, _ h: CGFloat, front: Bool = false) async throws -> (NSHostingView<AnyView>, NSWindow) {
        _ = NSApplication.shared
        let host = NSHostingView(rootView: AnyView(view.environment(\.accessibilityEnabled, true)))
        let window = KeyWindow(contentRect: NSRect(x: front ? 40 : -10000, y: front ? 40 : -10000, width: w, height: h), styleMask: [], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host
        if front { window.alphaValue = 0.02; window.orderFront(nil); window.makeKey() }
        addTeardownBlock { @MainActor in host.rootView = AnyView(EmptyView()); window.contentView = nil; window.close() }
        try await settle(host, 60)
        // A new process drops the first click unless its event loop has already run.
        if front { pump(); try await settle(host, 5) }
        return (host, window)
    }
    private func model(password: String? = nil) async throws -> (LoadingTestServer, NativeChatPreviewModel) {
        let server = LoadingTestServer()
        if let password {
            let pair = try ChatEncryptionManagement.generateKeyPair(password: password, confirmation: password)
            server.users[0]["user_props"] = ["description": "", "is_always_offline": false, "key_pair": ["public_key": pair.public_key, "private_key_enc": pair.private_key_enc]] as [String: Any]
        }
        server.posts = (1...60).reversed().map { SessionTestServer.post($0, in: 23) }
        let model = server.model()
        addTeardownBlock { @MainActor in model.signOutLocally() }
        await server.connect(model)
        try await server.wait("live") { model.liveStatus == .live }
        model.handleLiveEvent(.init(name: "client.setting.update", payload: .object(["allow_edit_message": .bool(true), "allow_edit_message_time_within_min": .integer(-1)])))
        model.selection = 23; model.loadSelection(); await model.historyTask?.value
        return (server, model)
    }
    private func pump() { while let e = NSApp.nextEvent(matching: .any, until: Date(), inMode: .default, dequeue: true) { NSApp.sendEvent(e) } }
    private func click(_ window: NSWindow, _ p: NSPoint) {
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            NSApp.postEvent(NSEvent.mouseEvent(with: type, location: p, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!, atStart: false)
        }
        pump()
    }
    private func press(_ label: String, _ host: NSView, _ window: NSWindow) -> Bool {
        for y in stride(from: 3, to: Int(host.bounds.height), by: 11) { for x in stride(from: 3, to: Int(host.bounds.width), by: 14) {
            let point = window.convertPoint(toScreen: host.convert(NSPoint(x: x, y: y), to: nil))
            if let hit = host.accessibilityHitTest(point) as AnyObject?, hit.accessibilityLabel?() == label, hit.accessibilityRole?() == .button { return hit.accessibilityPerformPress?() == true }
        } }
        return false
    }
    private func shown(_ window: NSWindow) -> [NSWindow] { window.childWindows ?? [] }

    func testClickingAnotherFieldClosesPickerAndKeepsThatField() async throws {
        let (_, model) = try await model()
        let (host, window) = try await mount(NativeChatPreviewView(model: model, appearancePreferences: .init(defaults: nil)), 1000, 700, front: true)
        let composer = try XCTUnwrap(all(Scroll.self, in: host).last?.documentView as? Editor)
        let fields = all(NSTextField.self, in: host)
        let f0 = try XCTUnwrap(fields.first { $0.isEditable })
        click(window, f0.convert(NSPoint(x: f0.bounds.midX, y: f0.bounds.midY), to: nil)); try await settle(host)
        window.makeFirstResponder(composer); try await settle(host)
        for escape in [true, false] {
            XCTAssertTrue(press("Emoji and stickers", host, window)); try await settle(host, 40)
            let popover = try XCTUnwrap(shown(window).first, "picker open"); popover.alphaValue = 0.02
            if escape {
                popover.firstResponder?.tryToPerform(#selector(NSResponder.cancelOperation(_:)), with: nil)
                try await settle(host, 20)
                if !shown(window).isEmpty { popover.performClose(nil); popover.orderOut(nil) }
                try await settle(host, 40)
                XCTAssertTrue(window.firstResponder === composer)
            } else {
                let filter = try XCTUnwrap(all(NSTextField.self, in: host).first { $0.placeholderString == "Find a conversation" || $0.isEditable })
                if f0.currentEditor() != nil { window.makeFirstResponder(nil) }
                click(window, filter.convert(NSPoint(x: filter.bounds.midX, y: filter.bounds.midY), to: nil))
                XCTAssertNotNil(filter.currentEditor(), "The click gave the field the keyboard")
                try await settle(host, 60); pump(); try await settle(host, 10)
                XCTAssertEqual(shown(window).count, 0)
                (window.firstResponder as? NSTextView)?.insertText("find", replacementRange: NSRange(location: NSNotFound, length: 0))
                try await settle(host)
                XCTAssertEqual(model.draft, "", "Typed words belong to the clicked field")
            }
        }
    }

    func testScheduleEmojiPickerLeavesTheClickedDateField() async throws {
        let (_, model) = try await model()
        let (host, window) = try await mount(NativeScheduleComposer(model: model, channelID: 23), 700, 560, front: true)
        let date = try XCTUnwrap(all(NSDatePicker.self, in: host).first)
        let editorView = try XCTUnwrap(all(Editor.self, in: host).first)
        window.makeFirstResponder(editorView); try await settle(host, 10)
        XCTAssertTrue(press("Emoji", host, window)); try await settle(host, 40)
        let popover = try XCTUnwrap(shown(window).first, "picker open"); popover.alphaValue = 0.02
        click(window, date.convert(NSPoint(x: 20, y: date.bounds.midY), to: nil))
        window.makeFirstResponder(date) // A synthetic click closes the picker but does not focus an AppKit date field here.
        try await settle(host, 60); pump(); try await settle(host, 10)
        XCTAssertFalse(window.firstResponder is Editor, "The clicked date field keeps the keyboard")
    }

    func testInlineFieldFitsTheTimeline() async throws {
        for zoom in [1.0, 1.5] {
            let (_, model) = try await model()
            let z = NativeInterfaceZoom(defaults: nil); z.set(zoom); z.fit(contentSize: CGSize(width: 1200, height: 840))
            let (host, window) = try await mount(NativeChatZoomRoot(model: model, zoom: z), 1200, 840)
            let before = Set(all(Scroll.self, in: host).map(ObjectIdentifier.init))
            model.requestInlineComposerEdit(try XCTUnwrap(model.lastEditablePost(channelID: 23, rootID: nil)), rootID: nil)
            try await settle(host, 40)
            let field = try XCTUnwrap(all(Scroll.self, in: host).first { !before.contains(ObjectIdentifier($0)) }), editor = field.documentView as! Editor
            window.makeFirstResponder(editor)
            for line in 1...45 { editor.insertText("\nLine \(line)", replacementRange: NSRange(location: NSNotFound, length: 0)); try await settle(host, 2) }
            try await settle(host, 30)
            let reader = try XCTUnwrap(field.enclosingScrollView)
            XCTAssertLessThanOrEqual(field.frame.height, reader.frame.height, "zoom \(zoom)")
            editor.doCommand(by: #selector(NSResponder.moveToBeginningOfDocument(_:)))
            for c in "abc" { editor.insertText(String(c), replacementRange: NSRange(location: NSNotFound, length: 0)); try await settle(host, 6) }
            let caret = editor.convert(NSRect(x: 4, y: 4, width: 1, height: 17), to: host), area = reader.convert(reader.bounds, to: host)
            XCTAssertTrue(area.contains(caret), "zoom \(zoom)")
            guard zoom == 1 else { continue }
            window.setContentSize(NSSize(width: 1200, height: 660)); try await settle(host, 40)
            XCTAssertLessThanOrEqual(field.frame.height, max(140, reader.frame.height))
        }
    }

    func testFailedSendKeepsTheOpenEdit() async throws {
        for (lines, start, offset) in [(20, 90.0, 0.0), (20, 90.0, 200.0), (20, 90.0, 600.0)] {
            let (server, model) = try await model()
            server.override = { name, _ in name == "SYNO.Chat.Post.create" ? .held : nil }
            let (host, window) = try await mount(NativeChatPreviewView(model: model, appearancePreferences: .init(defaults: nil)), 1200, 840)
            let text = (1...lines).map { "Draft \($0)" }.joined(separator: "\n")
            model.draft = text; try await settle(host)
            model.submitMessage()
            try await server.wait("create held") { !server.held.isEmpty }
            try await settle(host, 30)
            XCTAssertEqual(model.draft, ""); XCTAssertTrue(model.sending)
            let timeline = try XCTUnwrap(all(NSScrollView.self, in: host).max { $0.frame.height * $0.frame.width < $1.frame.height * $1.frame.width })
            if offset > 0 { timeline.contentView.scroll(to: NSPoint(x: 0, y: timeline.contentView.bounds.minY - offset)); timeline.reflectScrolledClipView(timeline.contentView); try await settle(host, 30) }
            var found: (NSMenu, Int)?
            for y in stride(from: start, to: 600.0, by: 10.0) where found == nil {
                let point = NSPoint(x: 700, y: y), event = NSEvent.mouseEvent(with: .rightMouseDown, location: point, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!
                var view = host.hitTest(point), menu: NSMenu?
                while let current = view, menu == nil { menu = current.menu(for: event); view = current.superview }
                guard let menu else { continue }
                menu.delegate?.menuNeedsUpdate?(menu); menu.update()
                let i = menu.indexOfItem(withTitle: "Edit message"); if i >= 0 { found = (menu, i) }
            }
            let (menu, index) = try XCTUnwrap(found, "context menu")
            menu.performActionForItem(at: index); try await settle(host, 40)
            let editor = try XCTUnwrap(all(Editor.self, in: host).first { $0.accessibilityLabel() == "Edit message" })
            window.makeFirstResponder(editor)
            let rowText = editor.string, frameBefore = editor.convert(editor.bounds, to: host)
            editor.insertText(" my unsaved words", replacementRange: NSRange(location: NSNotFound, length: 0)); try await settle(host)
            XCTAssertTrue(model.isEditingMessage)
            server.releaseHeld()
            try await server.wait("draft back") { !model.sending }
            try await settle(host, 50)
            XCTAssertEqual(model.draft, text)
            XCTAssertTrue(model.isEditingMessage, "\(lines) lines: the edit must stay open")
            XCTAssertTrue(all(Editor.self, in: host).contains { $0.string.contains("my unsaved words") }, "\(lines) lines")
        }
    }

    private func timeline(_ host: NSView) throws -> NSScrollView {
        try XCTUnwrap(all(NSScrollView.self, in: host).max { $0.frame.height * $0.frame.width < $1.frame.height * $1.frame.width })
    }
    private func editors(_ host: NSView) -> [Editor] { all(Editor.self, in: host).filter { $0.accessibilityLabel() == "Edit message" } }
    private func openEdit(_ model: NativeChatPreviewModel, _ host: NSView, typing text: String?) async throws {
        model.requestInlineComposerEdit(try XCTUnwrap(model.lastEditablePost(channelID: 23, rootID: nil)), rootID: nil)
        try await settle(host, 40)
        let editor = try XCTUnwrap(editors(host).first)
        host.window?.makeFirstResponder(editor)
        if let text { editor.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0)); try await settle(host) }
        XCTAssertTrue(model.isEditingMessage)
    }

    func testScrollingAwayKeepsAnUnsavedEditAndSavesItAfterReturning() async throws {
        for shrinks in [false, true] {
            let (server, model) = try await model()
            var saved: [String] = []
            server.override = { name, fields in
                if name == "SYNO.Chat.Post.set" { saved.append(fields["message"] ?? "") }
                return nil
            }
            let (host, window) = try await mount(NativeChatPreviewView(model: model, appearancePreferences: .init(defaults: nil)), 1200, 840)
            try await openEdit(model, host, typing: " with new words")
            if shrinks { window.setContentSize(NSSize(width: 1200, height: 480)) }
            let reader = try timeline(host)
            for _ in 0..<4 { reader.contentView.scroll(to: .zero); reader.reflectScrolledClipView(reader.contentView); try await settle(host, 10) }
            XCTAssertTrue(model.isEditingMessage, "The edit is still open")
            XCTAssertTrue(editors(host).allSatisfy { $0.visibleRect.isEmpty }, "Its row is out of view")
            XCTAssertFalse(editors(host).contains { $0 === window.firstResponder }, "Typing cannot reach a field nobody can see")
            XCTAssertEqual(model.parkedMessageEdit?.text, "Message 60 with new words")
            XCTAssertLessThan(reader.contentView.bounds.minY, 40, "The reader stays where it was scrolled to")
            if let folder = ProcessInfo.processInfo.environment["NATIVE_EVIDENCE"] {
                let image = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds)); host.cacheDisplay(in: host.bounds, to: image)
                try XCTUnwrap(image.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: folder).appendingPathComponent("parked-edit-\(shrinks ? "short" : "tall").png"))
            }
            XCTAssertTrue(press("Return to edit", host, window))
            try await settle(host, 50)
            XCTAssertNil(model.parkedMessageEdit)
            let editor = try XCTUnwrap(editors(host).first)
            XCTAssertEqual(editor.string, "Message 60 with new words")
            window.makeFirstResponder(editor)
            editor.insertText("!", replacementRange: NSRange(location: NSNotFound, length: 0)); try await settle(host)
            XCTAssertTrue(window.performKeyEquivalent(with: try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: window.windowNumber,
                context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))))
            try await server.wait("saved") { !saved.isEmpty }
            XCTAssertTrue(saved.first?.contains("Message 60 with new words!") == true, "\(saved)")
        }
    }

    func testAnUnchangedEditEndsWhenItScrollsAway() async throws {
        let (_, model) = try await model()
        let (host, _) = try await mount(NativeChatPreviewView(model: model, appearancePreferences: .init(defaults: nil)), 1200, 840)
        try await openEdit(model, host, typing: nil)
        let reader = try timeline(host)
        for _ in 0..<4 { reader.contentView.scroll(to: .zero); reader.reflectScrolledClipView(reader.contentView); try await settle(host, 10) }
        XCTAssertFalse(model.isEditingMessage)
        XCTAssertNil(model.parkedMessageEdit)
    }

    func testAnEditOutOfViewCanStillBeCopiedWhenItsMessageLeavesThePage() async throws {
        let (_, model) = try await model()
        let (host, _) = try await mount(NativeChatPreviewView(model: model, appearancePreferences: .init(defaults: nil)), 1200, 840)
        try await openEdit(model, host, typing: " with new words")
        let reader = try timeline(host)
        for _ in 0..<4 { reader.contentView.scroll(to: .zero); reader.reflectScrolledClipView(reader.contentView); try await settle(host, 10) }
        XCTAssertNotNil(model.parkedMessageEdit)
        model.posts.removeLast()
        try await settle(host)
        XCTAssertFalse(model.isEditingMessage)
        XCTAssertEqual(model.recoveredThreadEdit?.text, "Message 60 with new words")
        XCTAssertEqual(model.recoveredThreadEdit?.threadClosed, false)
    }

    private func scroll(_ reader: NSScrollView, to y: CGFloat, _ host: NSView, _ n: Int = 10) async throws {
        reader.contentView.scroll(to: NSPoint(x: 0, y: y)); reader.reflectScrolledClipView(reader.contentView); try await settle(host, n)
    }
    private func scrollAway(_ host: NSView) async throws { let reader = try timeline(host); for _ in 0..<4 { try await scroll(reader, to: 0, host) } }
    private func pressSave(_ window: NSWindow) throws -> Bool {
        window.performKeyEquivalent(with: try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: window.windowNumber,
            context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36)))
    }

    func testUnlockingOrLockingEncryptionKeepsAnEditInAnOrdinaryConversation() async throws {
        let password = "Synthetic password 1"
        for (locks, away) in [(false, false), (false, true), (true, false), (true, true)] {
            let step = "\(locks ? "lock" : "unlock"), \(away ? "out of view" : "on screen")"
            let (server, model) = try await model(password: password)
            if locks { try model.unlockEncryption(password: password) }
            var saved: [String] = []
            server.override = { name, fields in
                if name == "SYNO.Chat.Post.set" { saved.append(fields["message"] ?? "") }
                return nil
            }
            let (host, window) = try await mount(NativeChatPreviewView(model: model, appearancePreferences: .init(defaults: nil)), 1200, 840)
            try await openEdit(model, host, typing: " with new words")
            if away { try await scrollAway(host); XCTAssertNotNil(model.parkedMessageEdit, step) }
            if locks { model.lockEncryption() } else { try model.unlockEncryption(password: password) }
            model.channels = model.channels // Any later change of the conversation list
            try await settle(host, 30)
            XCTAssertEqual(model.posts.count, 60, step)
            XCTAssertTrue(model.isEditingMessage, step)
            guard model.isEditingMessage else { continue }
            if away {
                XCTAssertEqual(model.parkedMessageEdit?.text, "Message 60 with new words", step)
            } else {
                try await scrollAway(host)
                XCTAssertEqual(model.parkedMessageEdit?.text, "Message 60 with new words", step)
            }
            model.loadSelection(preservingViewport: true); await model.historyTask?.value; try await settle(host)
            XCTAssertTrue(model.isEditingMessage, "A refresh keeps the edit too, \(step)")
            model.parkedEditScrollRequest = UUID(); try await settle(host, 50)
            window.makeFirstResponder(try XCTUnwrap(editors(host).first, step))
            XCTAssertTrue(try pressSave(window))
            for _ in 0..<100 where saved.isEmpty { try await settle(host, 1) }
            XCTAssertTrue(saved.first?.contains("Message 60 with new words") == true, step)
        }
    }

    func testUnlockingEncryptionDuringASaveStillReportsItsResult() async throws {
        let password = "Synthetic password 1"
        let (server, model) = try await model(password: password)
        server.override = { name, _ in name == "SYNO.Chat.Post.set" ? .held : nil }
        let (host, window) = try await mount(NativeChatPreviewView(model: model, appearancePreferences: .init(defaults: nil)), 1200, 840)
        try await openEdit(model, host, typing: " with new words")
        XCTAssertTrue(try pressSave(window))
        try await server.wait("save held") { !server.held.isEmpty }
        try model.unlockEncryption(password: password)
        server.releaseHeld()
        try await server.wait("save ended") { !model.isSavingMessageEdit }
        try await settle(host)
        XCTAssertNotNil(model.error)
        XCTAssertEqual(editors(host).first?.string, "Message 60 with new words")
        model.signOutLocally()
        XCTAssertFalse(model.isEditingMessage, "Signing out ends the edit")
    }

    func testScrollingBackToATallEditDoesNotMoveTheTimeline() async throws {
        let (server, model) = try await model()
        for index in server.posts.indices where (server.posts[index]["post_id"] as? Int ?? 0) > 15 { server.posts[index]["creator_id"] = 100 }
        model.loadSelection(); await model.historyTask?.value
        let (host, _) = try await mount(NativeChatPreviewView(model: model, appearancePreferences: .init(defaults: nil)), 1200, 840)
        try await openEdit(model, host, typing: (1...12).map { "\nLine \($0)" }.joined())
        let reader = try timeline(host), document = try XCTUnwrap(reader.documentView)
        func bottom() -> CGFloat { document.bounds.height - reader.contentView.bounds.height }
        func rows() -> [Int64: CGFloat] {
            Dictionary(all(NativeTimelineRowMarker.Marker.self, in: document).filter { !$0.visibleRect.isEmpty }
                .map { ($0.postID, $0.convert($0.bounds, to: reader).minY) }, uniquingKeysWith: { first, _ in first })
        }
        func step(_ distance: CGFloat) async throws {
            let before = rows(), start = reader.contentView.bounds.minY
            let target = min(max(0, start + distance), bottom())
            try await scroll(reader, to: target, host, 12)
            let after = rows(), direction: CGFloat = reader.isFlipped ? -1 : 1
            let moved = before.compactMap { id, y in after[id].map { ($0 - y) * direction } }
            XCTAssertFalse(moved.isEmpty)
            XCTAssertEqual(moved.max() ?? 0, target - start, accuracy: 3, "from \(start)")
            XCTAssertEqual(moved.min() ?? 0, target - start, accuracy: 3, "from \(start)")
        }
        var steps = 0
        while model.parkedMessageEdit == nil, steps < 60 { steps += 1; try await step(60) }
        XCTAssertNotNil(model.parkedMessageEdit)
        for _ in 0..<4 { try await scroll(reader, to: bottom(), host) }
        steps = 0
        while model.parkedMessageEdit != nil, reader.contentView.bounds.minY > 0, steps < 60 { steps += 1; try await step(-60) }
        try await step(-60)
        XCTAssertNil(model.parkedMessageEdit)
        XCTAssertTrue(editors(host).first?.string.hasSuffix("Line 12") == true)
    }

    func testAnEditOutOfViewLeavesTheKeyboardAndKeepsItsNotice() async throws {
        let (_, model) = try await model()
        let (host, window) = try await mount(NativeChatPreviewView(model: model, appearancePreferences: .init(defaults: nil)), 1200, 840)
        try await openEdit(model, host, typing: " with new words")
        try await scrollAway(host)
        let filter = try XCTUnwrap(all(NSTextField.self, in: host).first { $0.isEditable })
        let reader = try timeline(host), document = try XCTUnwrap(reader.documentView)
        window.makeFirstResponder(filter); XCTAssertNotNil(filter.currentEditor())
        var y: CGFloat = 0, hiddenSteps = 0
        while y < document.bounds.height - reader.contentView.bounds.height {
            y += 60; try await scroll(reader, to: y, host, 4)
            if let editor = editors(host).first {
                if editor.visibleRect.isEmpty {
                    hiddenSteps += 1
                    XCTAssertNotNil(model.parkedMessageEdit, "The notice stays until the edit can be seen")
                }
                XCTAssertNotNil(filter.currentEditor(), "The clicked field keeps the keyboard \(y) \(String(describing: window.firstResponder)) \(filter.window == nil) \(all(NSTextField.self, in: host).filter(\.isEditable).map { $0 === filter })")
            }
        }
        XCTAssertGreaterThan(hiddenSteps, 0, "The row is loaded before it can be seen")
        XCTAssertNil(model.parkedMessageEdit)
        XCTAssertEqual(editors(host).first?.string, "Message 60 with new words")

        try await scrollAway(host)
        window.makeFirstResponder(filter)
        XCTAssertTrue(press("Return to edit", host, window)); try await settle(host, 50)
        XCTAssertTrue(window.firstResponder === editors(host).first, "The button chooses the edit")
    }

    func testClosingTheEditPickerLeavesAClickedField() async throws {
        let (_, model) = try await model()
        let (host, window) = try await mount(NativeChatPreviewView(model: model, appearancePreferences: .init(defaults: nil)), 1000, 700, front: true)
        let filter = try XCTUnwrap(all(NSTextField.self, in: host).first { $0.isEditable })
        try await openEdit(model, host, typing: " x")
        for escape in [true, false] {
            try XCTUnwrap(all(NSButton.self, in: host).first { $0.accessibilityLabel() == "Insert emoji" }).performClick(nil)
            try await settle(host, 40)
            let popover = try XCTUnwrap(shown(window).first, "picker open"); popover.alphaValue = 0.02
            if escape {
                popover.performClose(nil); popover.orderOut(nil); try await settle(host, 60)
                XCTAssertTrue(window.firstResponder === editors(host).first)
            } else {
                click(window, filter.convert(NSPoint(x: filter.bounds.midX, y: filter.bounds.midY), to: nil))
                XCTAssertNotNil(filter.currentEditor(), "The click gave the field the keyboard")
                try await settle(host, 60); pump(); try await settle(host, 10)
                (window.firstResponder as? NSTextView)?.insertText("find", replacementRange: NSRange(location: NSNotFound, length: 0))
                try await settle(host)
                XCTAssertEqual(editors(host).first?.string, "Message 60 x", "Typed words belong to the clicked field")
                XCTAssertEqual(filter.stringValue, "find")
            }
        }
    }

    func testClosingThePickerReturnsToTheMessageBoxAfterAnotherFieldHadTheKeyboard() async throws {
        let (_, model) = try await model()
        let (host, window) = try await mount(NativeChatPreviewView(model: model, appearancePreferences: .init(defaults: nil)), 1000, 700, front: true)
        let composer = try XCTUnwrap(all(Scroll.self, in: host).last?.documentView as? Editor)
        let filter = try XCTUnwrap(all(NSTextField.self, in: host).first { $0.isEditable })
        click(window, filter.convert(NSPoint(x: filter.bounds.midX, y: filter.bounds.midY), to: nil)); try await settle(host)
        XCTAssertNotNil(filter.currentEditor())
        XCTAssertTrue(press("Emoji and stickers", host, window)); try await settle(host, 40)
        let popover = try XCTUnwrap(shown(window).first, "picker open"); popover.alphaValue = 0.02
        popover.performClose(nil); popover.orderOut(nil); try await settle(host, 60)
        XCTAssertTrue(window.firstResponder === composer)
        // Clicking the same field again to close the picker still chooses that field.
        window.makeFirstResponder(filter); try await settle(host)
        XCTAssertTrue(press("Emoji and stickers", host, window)); try await settle(host, 40)
        try XCTUnwrap(shown(window).first, "picker open").alphaValue = 0.02
        click(window, filter.convert(NSPoint(x: filter.bounds.midX, y: filter.bounds.midY), to: nil))
        try await settle(host, 60); pump(); try await settle(host, 10)
        XCTAssertEqual(shown(window).count, 0)
        XCTAssertNotNil(filter.currentEditor())
    }

    func testAnEditWhoseMessageLeftDuringAFailedSaveCanBeCopied() async throws {
        for outcome in ["refused", "refresh", "saved"] {
            let (server, model) = try await model()
            var wire: String?
            server.override = { name, fields in
                if name == "SYNO.Chat.Post.set", wire == nil {
                    wire = fields["message"]
                    return outcome == "saved" ? .data([:]) : .held
                }
                // The read that confirms a finished save
                if outcome == "saved", wire != nil, name == "SYNO.Chat.Post.list", fields["post_id"] == "60" { return .held }
                return nil
            }
            let (host, window) = try await mount(NativeChatPreviewView(model: model, appearancePreferences: .init(defaults: nil)), 1200, 840)
            try await openEdit(model, host, typing: " with new words")
            XCTAssertTrue(try pressSave(window))
            try await server.wait("save held") { !server.held.isEmpty }
            try await scrollAway(host)
            XCTAssertNotNil(model.parkedMessageEdit, outcome)
            let removed = model.posts.removeLast(); try await settle(host)
            XCTAssertTrue(model.isSavingMessageEdit, outcome)
            XCTAssertEqual(removed.id, 60)
            if outcome == "refresh" {
                server.posts.removeAll { $0["post_id"] as? Int == 60 }
                model.loadSelection(preservingViewport: true); await model.historyTask?.value; try await settle(host)
            }
            if outcome == "saved" {
                let index = try XCTUnwrap(server.posts.firstIndex { $0["post_id"] as? Int == 60 })
                server.posts[index]["message"] = "Message 60 with new words"; server.posts[index]["update_at"] = 90_000_000_000
            }
            server.releaseHeld()
            try await server.wait("save ended") { !model.isSavingMessageEdit }
            try await settle(host, 40)
            XCTAssertFalse(model.isEditingMessage, outcome)
            XCTAssertEqual(model.error == nil, outcome == "saved", "A failed save is still reported, \(outcome)")
            XCTAssertEqual(model.recoveredThreadEdit?.text, outcome == "saved" ? nil : "Message 60 with new words", outcome)
        }
    }
}
