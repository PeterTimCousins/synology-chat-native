import AppKit
import SwiftUI
import XCTest
@testable import SynologyChatNative

/// More messages were missed than a refresh reads back.
@MainActor final class NativeLongAbsenceTests: XCTestCase {
    typealias Server = NativeUnreadOpeningTests.Server

    private func open(_ server: Server) async throws -> NativeChatPreviewModel {
        let model = server.session.model()
        await server.session.connect(model)
        addTeardownBlock { @MainActor in model.signOutLocally() }
        try await server.session.wait("live") { model.liveStatus == .live }
        model.selection = 23; model.loadSelection(); await model.historyTask?.value
        XCTAssertEqual(model.posts.last?.id, 50)
        return model
    }
    /// Messages up to `last` arrive while the Mac is away, and the conversation list says how many are unread.
    private func miss(_ last: Int, _ server: Server, viewed: Int = 50) {
        server.rows[23]! += (51...last).map { server.row($0, text: "Missed \($0)") }
        server.set(["unread": last - viewed, "last_view_at": NativeUnreadOpeningTests.time(viewed)])
        server.pages = []; server.views = []
    }
    private func resync(_ model: NativeChatPreviewModel, _ server: Server) async throws {
        model.resyncAfterConnection()
        try await server.session.wait("refresh") { !model.loadingHistory }
    }
    private func exactReads(_ server: Server) {
        server.session.answers["SYNO.Chat.Post.get"] = { fields in
            let id = Int((fields["post_id"] ?? fields["post_ids"] ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "[]"))) ?? 0
            guard let row = server.rows[23]!.first(where: { $0["post_id"] as? Int == id }) else { return nil }
            return ["posts": [row]].merging(row) { first, _ in first }
        }
    }
    private func note(_ model: NativeChatPreviewModel, _ id: Int64, atBottom: Bool) {
        model.noteTimelineViewport(postID: id, atBottom: atBottom, token: model.historyViewportToken, account: model.accountGeneration, channelID: 23)
    }

    func testAReaderAtTheBottomContinuesAtTheFirstUnreadMessage() async throws {
        let server = Server(count: 50, viewed: 50), model = try await open(server)
        note(model, 45, atBottom: true)
        model.updateReadingVisibility(active: true, atBottom: true)
        miss(450, server)
        try await resync(model, server)
        XCTAssertNil(model.error)
        XCTAssertEqual(model.posts.map(\.id), Array(20...80))
        XCTAssertEqual(model.scrollPostID, 51); XCTAssertEqual(model.newMessagesPostID, 51)
        XCTAssertTrue(model.openedAtUnread); XCTAssertTrue(model.pageEndsEarly); XCTAssertFalse(model.refreshFailed)
        try await server.session.wait("count") { model.newMessageCount == 400 }
        note(model, 75, atBottom: true)
        model.updateReadingVisibility(active: true, atBottom: true)
        try await server.session.settle()
        XCTAssertEqual(server.views, [], "The end of this page is not the end of the conversation")
    }

    func testAReaderInOlderMessagesStaysAndLoadsTheRestWithoutAGap() async throws {
        let server = Server(count: 50, viewed: 50), model = try await open(server)
        let token = model.historyViewportToken, scroll = model.historyScrollRevision, latest = model.latestHistoryScrollRevision
        note(model, 30, atBottom: false)
        miss(450, server)
        try await resync(model, server)
        XCTAssertNil(model.error); XCTAssertFalse(model.refreshFailed)
        XCTAssertEqual(model.historyViewportToken, token)
        XCTAssertEqual(model.historyScrollRevision, scroll); XCTAssertEqual(model.latestHistoryScrollRevision, latest)
        XCTAssertEqual(model.posts.map(\.id), Array(15...50))
        XCTAssertTrue(model.pageEndsEarly); XCTAssertTrue(model.canLoadNewer); XCTAssertTrue(model.canLoadOlder)
        try await server.session.wait("count") { model.newMessageCount == 400 }

        // Another absence, and a message that arrives now, still leave the page where it ended.
        try await resync(model, server)
        model.handleLiveEvent(.init(name: "client.post.create", payload: .object(["channel_id": .integer(23), "post_id": .integer(450)])))
        try await server.session.wait("arrival") { model.eventTasks.isEmpty }
        XCTAssertEqual(model.posts.last?.id, 50)
        note(model, 50, atBottom: true)
        model.updateReadingVisibility(active: true, atBottom: true)
        try await server.session.settle()
        XCTAssertEqual(server.views, [])

        while model.pageEndsEarly {
            let end = model.posts.last!.id
            await model.loadNewer()
            XCTAssertGreaterThan(model.posts.last!.id, end)
            XCTAssertEqual(server.views, [])
        }
        XCTAssertEqual(model.posts.map(\.id), Array(15...450))
        XCTAssertEqual(model.newMessagesPostID, 51)
        note(model, 445, atBottom: true)
        model.updateReadingVisibility(active: true, atBottom: true)
        try await server.session.wait("read") { server.views == [NativeUnreadOpeningTests.time(450)] }
    }

    func testLatestMessagesStillOpensTheEnd() async throws {
        let server = Server(count: 50, viewed: 50), model = try await open(server)
        note(model, 30, atBottom: false)
        miss(450, server)
        try await resync(model, server)
        model.showLatestMessages()
        await model.historyTask?.value
        XCTAssertEqual(model.posts.map(\.id), Array(421...450))
        XCTAssertFalse(model.pageEndsEarly); XCTAssertFalse(model.missesLaterMessages)
    }

    func testAMessageArrivingDuringTheRefreshDoesNotHideTheGap() async throws {
        for fails in [false, true] {
            let server = Server(count: 50, viewed: 50), model = try await open(server)
            defer { model.signOutLocally() }
            note(model, 30, atBottom: false)
            miss(450, server)
            let good = server.session.answers["SYNO.Chat.Post.list"]!
            var pages = 0
            server.session.answers["SYNO.Chat.Post.list"] = { fields in
                if fields["post_id"] != nil { pages += 1 }
                if pages == 4 {
                    // Live before the refresh has caught up.
                    if !model.posts.contains(where: { $0.id == 450 }) {
                        model.posts.append(try! JSONDecoder().decode(ChatPost.self, from: JSONSerialization.data(withJSONObject: server.row(450, text: "Live"))))
                    }
                    if fails { return ["unexpected": true] }
                }
                return good(fields)
            }
            try await resync(model, server)
            server.session.answers["SYNO.Chat.Post.list"] = good
            if fails {
                XCTAssertNotNil(model.error); XCTAssertTrue(model.refreshFailed)
                XCTAssertEqual(model.posts.last?.id, 450)
                // The next refresh starts from the last message that is known to have nothing missing before it.
                try await resync(model, server)
            }
            XCTAssertNil(model.error)
            XCTAssertEqual(model.posts.map(\.id), Array(15...50), "failed first: \(fails)")
            XCTAssertTrue(model.pageEndsEarly); XCTAssertFalse(model.refreshFailed)
        }
    }

    func testAReaderInLiveMessagesAfterTheGapContinuesAtTheFirstUnreadMessage() async throws {
        for editing in [false, true] {
            let server = Server(count: 50, viewed: 50), model = try await open(server)
            defer { model.signOutLocally() }
            exactReads(server)
            note(model, 45, atBottom: true)
            miss(450, server)
            let good = server.session.answers["SYNO.Chat.Post.list"]!
            server.session.answers["SYNO.Chat.Post.list"] = { _ in ["unexpected": true] }
            try await resync(model, server)
            server.session.answers["SYNO.Chat.Post.list"] = good
            XCTAssertTrue(model.refreshFailed)
            for id in 451...470 {
                server.rows[23]!.append(server.row(id, text: "Live"))
                model.handleLiveEvent(.init(name: "client.post.create", payload: .object(["channel_id": .integer(23), "post_id": .integer(Int64(id))])))
                try await server.session.wait("arrival") { model.posts.last?.id == Int64(id) }
            }
            XCTAssertEqual(model.posts.map(\.id), Array(21...50) + Array(451...470))
            note(model, 455, atBottom: false)
            if editing { model.beginMessageEditing(owner: UUID(), post: model.posts[20]) }
            try await resync(model, server)
            XCTAssertNil(model.error); XCTAssertFalse(model.refreshFailed); XCTAssertTrue(model.pageEndsEarly)
            if editing {
                // The next refresh must not go back to the message after the gap either.
                try await resync(model, server)
                XCTAssertEqual(model.posts.map(\.id), Array(20...Int64(model.posts.last!.id)))
                XCTAssertLessThan(model.posts.last!.id, 100)
            } else {
                XCTAssertEqual(model.posts.map(\.id), Array(20...80)); XCTAssertEqual(model.scrollPostID, 51)
            }
            note(model, 51, atBottom: true)
            model.updateReadingVisibility(active: true, atBottom: true)
            while model.pageEndsEarly { await model.loadNewer() }
            XCTAssertEqual(model.posts.map(\.id), Array(20...470), "editing: \(editing)")
            XCTAssertEqual(server.views, [])
        }
    }

    func testAMessageSentDuringTheRefreshStaysOnScreen() async throws {
        for bottom in [true, false] {
            let server = Server(count: 50, viewed: 50), model = try await open(server)
            defer { model.signOutLocally() }
            exactReads(server)
            note(model, 40, atBottom: bottom)
            miss(450, server)
            let good = server.session.answers["SYNO.Chat.Post.list"]!
            model.draft = "Mine"
            var reads = 0, shown: [Int64] = []
            server.session.answers["SYNO.Chat.Post.list"] = { fields in
                reads += 1
                if reads == 4 { Task { await model.send(); if model.loadingHistory { shown = model.posts.suffix(2).map(\.id) } } }
                return good(fields)
            }
            try await resync(model, server)
            XCTAssertEqual(server.sent.count, 1)
            XCTAssertEqual(shown, [50, 451], "Confirmed while the refresh was still reading")
            XCTAssertNil(model.error)
            XCTAssertEqual(model.posts.map(\.id), Array(422...451), "at the bottom: \(bottom)")
            XCTAssertFalse(model.pageEndsEarly)
        }
    }

    func testMessagesThatChangedDuringTheAbsenceAreUpdatedWhenThePageStays() async throws {
        for name in ["editing", "no place"] {
            let server = Server(count: 50, viewed: 50), model = try await open(server)
            defer { model.signOutLocally() }
            exactReads(server)
            note(model, 45, atBottom: true)
            await model.openThread(try XCTUnwrap(model.posts.first { $0.id == 47 }))
            if name == "editing" { model.beginMessageEditing(owner: UUID(), post: try XCTUnwrap(model.posts.first { $0.id == 47 })) }
            else { server.aroundViewTime = { _ in ["unexpected": true] } }
            miss(450, server)
            // The last known message is one of those deleted.
            server.rows[23]!.removeAll { [48, 50].contains($0["post_id"] as? Int) }
            let index = try XCTUnwrap(server.rows[23]!.firstIndex { $0["post_id"] as? Int == 25 })
            server.rows[23]![index].merge(["message": "Edited", "update_at": NativeUnreadOpeningTests.time(400)]) { _, new in new }
            try await resync(model, server)
            XCTAssertNil(model.error, name); XCTAssertTrue(model.pageEndsEarly, name)
            XCTAssertEqual(model.threadRoot?.id, 47, "The thread stays open")
            XCTAssertEqual(model.posts.first { $0.id == 25 }?.message, "Edited", name)
            XCTAssertEqual(model.posts.suffix(3).map(\.id), [47, 49, 51], name)
        }
    }

    func testMessagesReadOnAnotherDeviceOpenAtTheEnd() async throws {
        let server = Server(count: 50, viewed: 50), model = try await open(server)
        note(model, 45, atBottom: true)
        miss(450, server, viewed: 450)
        // The list is read before the connection comes back.
        await model.refreshThreadCollectionChannels()
        try await server.session.wait("list") { model.selectedChannel?.last_view_at == Double(NativeUnreadOpeningTests.time(450)) }
        server.pages = []
        try await resync(model, server)
        XCTAssertNil(model.error)
        XCTAssertEqual(model.posts.map(\.id), Array(421...450)); XCTAssertFalse(model.pageEndsEarly)
    }

    func testMessagesReadOnAnotherDeviceOpenAtTheEndBeforeTheListIsRead() async throws {
        for listFails in [false, true] {
            let server = Server(count: 50, viewed: 50), model = try await open(server)
            defer { model.signOutLocally() }
            note(model, 45, atBottom: true)
            miss(450, server, viewed: 450)
            XCTAssertEqual(model.selectedChannel?.last_view_at, Double(NativeUnreadOpeningTests.time(50)))
            if listFails { server.session.answers["SYNO.Chat.Channel.list"] = { _ in ["unexpected": true] } }
            try await resync(model, server)
            XCTAssertNil(model.error)
            // Without the list, the messages count as unread rather than being skipped.
            XCTAssertEqual(model.posts.map(\.id), listFails ? Array(20...80) : Array(421...450))
            XCTAssertEqual(model.pageEndsEarly, listFails)
        }
    }

    func testReadersShowTheNewestMessageWhenEverythingWasReadElsewhere() async throws {
        let long = String(repeating: "Long text ", count: 90)
        for name in ["standard", "native"] {
            for tall in [{ $0 % 3 == 0 }, { $0 > 595 }] as [(Int) -> Bool] {
                let server = Server(count: 100, viewed: 100, text: { $0 % 7 == 0 ? long : "Message \($0)" })
                let model = server.session.model()
                await server.session.connect(model)
                defer { model.signOutLocally() }
                try await server.session.wait("live") { model.liveStatus == .live }
                var view = NativeChatPreviewView(model: model, appearancePreferences: .init(defaults: nil))
                if name == "native" { view = view.usingNativeMessageViewport() }
                let host = NSHostingView(rootView: view)
                let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 1100, height: 720), styleMask: [], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false; window.contentView = host
                defer { window.contentView = nil; window.close() }
                let reader = NativeUnreadOpeningTests.Reader(name: name, model: model, host: host, window: window)
                try await reader.settle(10); reader.activate()
                model.selection = 23
                try await server.session.wait("opened") { !model.posts.isEmpty && !model.loadingHistory }
                try await reader.settle()
                XCTAssertTrue(try reader.atBottom, name)
                server.rows[23]! += (101...600).map { server.row($0, text: tall($0) ? long : "Missed \($0)") }
                server.set(["unread": 0, "last_view_at": NativeUnreadOpeningTests.time(600)])
                model.resyncAfterConnection()
                try await server.session.wait("latest") { model.posts.last?.id == 600 && !model.loadingHistory }
                try await reader.settle()
                XCTAssertTrue(try reader.atBottom, name)
                XCTAssertNotNil(try reader.offset(600), name)
            }
        }
    }

    func testOpenWorkKeepsThePageAndAFailedContinuationSkipsNothing() async throws {
        for (name, prepare) in [
            ("editing", { (model: NativeChatPreviewModel, _: Server) in model.beginMessageEditing(owner: UUID(), post: model.posts[20]) }),
            ("no place", { (_: NativeChatPreviewModel, server: Server) in server.aroundViewTime = { _ in ["unexpected": true] } })
        ] {
            let server = Server(count: 50, viewed: 50), model = try await open(server)
            defer { model.signOutLocally() }
            note(model, 45, atBottom: true)
            miss(450, server)
            prepare(model, server)
            try await resync(model, server)
            XCTAssertEqual(model.posts.last?.id, 51, name + ": the first missed message comes with the check of the known ones")
            XCTAssertTrue(model.pageEndsEarly, name); XCTAssertNil(model.error, name)
            note(model, 50, atBottom: true)
            model.updateReadingVisibility(active: true, atBottom: true)
            try await server.session.settle()
            XCTAssertEqual(server.views, [], name)
        }
    }

    func testReadersMoveToTheFirstUnreadMessageOrStayInPlace() async throws {
        for (name, bottom) in [("standard", true), ("native", true), ("table", true), ("standard", false), ("native", false), ("table", false)] {
            let server = Server(count: 100, viewed: 100)
            let model = server.session.model()
            await server.session.connect(model)
            defer { model.signOutLocally() }
            try await server.session.wait("live") { model.liveStatus == .live }
            var view = NativeChatPreviewView(model: model, appearancePreferences: .init(defaults: nil))
            if name == "native" { view = view.usingNativeMessageViewport() }
            #if DEBUG
            if name == "table" { view = view.usingNativeTableTimeline() }
            #else
            if name == "table" { continue }
            #endif
            let host = NSHostingView(rootView: view)
            let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 1100, height: 720), styleMask: [], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false; window.contentView = host
            defer { window.contentView = nil; window.close() }
            let reader = NativeUnreadOpeningTests.Reader(name: name, model: model, host: host, window: window)
            try await reader.settle(10); reader.activate()
            model.selection = 23
            try await server.session.wait("opened") { !model.posts.isEmpty && !model.loadingHistory }
            try await reader.settle()
            if !bottom { try await reader.gesture(toBottom: 300) }
            let before = try reader.offset(90)
            server.rows[23]! += (101...600).map { server.row($0, text: "Missed \($0)") }
            server.set(["unread": 500]); server.views = []; server.pages = []
            model.resyncAfterConnection()
            try await server.session.wait("refresh") { model.pageEndsEarly && !model.loadingHistory }
            try await reader.settle()
            XCTAssertNil(model.error, name)
            if bottom {
                let offset = try XCTUnwrap(try reader.offset(101), name)
                XCTAssertGreaterThan(offset, 90, name); XCTAssertLessThan(offset, 150, name)
            } else {
                XCTAssertEqual(try XCTUnwrap(try reader.offset(90), name), try XCTUnwrap(before), accuracy: 4, name)
                XCTAssertEqual(model.posts.last?.id, 100, name)
                try await reader.gesture(toBottom: 0)
                try await server.session.wait("newer") { model.posts.last?.id == 130 && !model.loadingHistory }
                try await reader.settle(20)
                XCTAssertFalse(try reader.atBottom, name)
            }
            XCTAssertEqual(server.views, [], name + " read messages that were not shown")
        }
    }
}
