#if DEBUG
import AppKit
import SwiftUI
import XCTest
@testable import SynologyChatNative

/// The small date at the top of the messages, in every main timeline reader.
@MainActor final class NativeScrollingDateTests: XCTestCase {
    typealias Server = NativeUnreadOpeningTests.Server
    typealias Reader = NativeUnreadOpeningTests.Reader

    /// Noon, so that no time zone or clock change moves a message to another day.
    private static func noon(_ day: Int) -> Date {
        let calendar = Calendar.current
        let first = calendar.date(from: DateComponents(year: 2026, month: 3, day: 2, hour: 12))!
        return calendar.date(byAdding: .day, value: day, to: first)!
    }
    /// Twelve messages each day.
    private static func date(_ id: Int) -> Date { noon((id - 1) / 12).addingTimeInterval(Double((id - 1) % 12) * 60) }

    private func server(count: Int = 200, viewed: Int? = nil) -> Server {
        let server = Server(count: count, viewed: viewed ?? count)
        for index in server.rows[23]!.indices {
            server.rows[23]![index]["create_at"] = Int(Self.date(index + 1).timeIntervalSince1970 * 1000)
        }
        server.set(["last_view_at": Int(Self.date(viewed ?? count).timeIntervalSince1970 * 1000)])
        return server
    }
    private func model(_ server: Server) async throws -> NativeChatPreviewModel {
        let model = server.session.model()
        await server.session.connect(model)
        addTeardownBlock { @MainActor in model.signOutLocally() }
        try await server.session.wait("live") { model.liveStatus == .live }
        return model
    }
    private func read(_ server: Server, style: ChatAppearanceStyle = .dark, _ body: (Reader, NativeScrollingDate) async throws -> Void) async throws {
        // Its answers do not keep it alive.
        defer { withExtendedLifetime(server) {} }
        for name in ["standard", "native", "table"] {
            NativeScrollingDate.latest = nil
            server.session.extraAPIs = ["SYNO.Chat.User.Preference"]
            server.session.answers["SYNO.Chat.User.Preference.get"] = { _ in ["preferences": ["theme_style": style.rawValue, "theme_background": 0]] }
            let model = try await model(server)
            defer { model.signOutLocally() }
            let appearance = NativeAppearancePreferences(defaults: nil)
            appearance.followsAccount = true
            XCTAssertEqual(model.appearanceSettings?.style, style)
            var view = NativeChatPreviewView(model: model, appearancePreferences: appearance)
            if name == "native" { view = view.usingNativeMessageViewport() }
            if name == "table" { view = view.usingNativeTableTimeline() }
            let host = NSHostingView(rootView: view.environment(\.accessibilityEnabled, true))
            host.appearance = NSAppearance(named: style == .dark ? .darkAqua : .aqua)
            let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 1100, height: 600), styleMask: [], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false; window.contentView = host
            defer { window.contentView = nil; window.close() }
            let reader = Reader(name: name, model: model, host: host, window: window)
            try await reader.settle(10); reader.activate()
            model.selection = 23
            try await server.session.wait("opened") { model.selection == 23 && !model.posts.isEmpty && !model.loadingHistory }
            try await reader.settle()
            try await body(reader, try XCTUnwrap(NativeScrollingDate.latest, name))
        }
    }
    /// Puts the message this far below the top. The virtual readers mount only the rows near the view.
    private func place(_ id: Int64, at offset: CGFloat, _ reader: Reader) async throws {
        for _ in 0..<40 {
            let y = try reader.scroll.documentVisibleRect.minY
            if let now = try reader.offset(id) {
                if abs(now - offset) <= 1 { break }
                try await reader.step(toTop: y + now - offset)
            } else { try await reader.step(toTop: y - 150) }
            try await reader.settle(4)
        }
        XCTAssertEqual(try XCTUnwrap(try reader.offset(id), reader.name), offset, accuracy: 1, reader.name)
    }
    /// The first message with enough of itself in view to be read.
    private func top(_ reader: Reader) throws -> (id: Int64, offset: CGFloat) {
        let scroll = try reader.scroll, document = try XCTUnwrap(scroll.documentView), visible = scroll.documentVisibleRect
        let rows = reader.views(NativeTimelineRowMarker.Marker.self, in: document).compactMap { marker -> (id: Int64, offset: CGFloat)? in
            let frame = marker.convert(marker.bounds, to: document)
            guard frame.height > 0, frame.intersection(visible).height >= min(20, frame.height) else { return nil }
            return (marker.postID, frame.minY - visible.minY)
        }
        return try XCTUnwrap(rows.min { $0.offset < $1.offset }, reader.name)
    }
    /// The label names the day of the first message in view, unless a line for that day stands above it.
    @discardableResult private func check(_ reader: Reader, _ date: NativeScrollingDate, line: UInt = #line) throws -> Bool {
        let first = try top(reader)
        let hasLine = (first.id - 1) % 12 == 0 || first.id == reader.model.newMessagesPostID
        if hasLine, first.offset > NativeTimelineDayDivider.spacing {
            XCTAssertNil(date.day, "\(reader.name) repeats the line above \(first)", line: line); return false
        }
        XCTAssertEqual(date.day?.start, Calendar.current.startOfDay(for: Self.date(Int(first.id))), "\(reader.name) \(first)", line: line)
        return true
    }

    func testTheDateFollowsTheFirstMessageInViewAndGivesWayToItsOwnLine() async throws {
        try await read(server(count: 40)) { reader, date in
            var shown = 0, hidden = 0
            let end = try reader.scroll.documentVisibleRect.minY
            for step in 0...45 {
                try await reader.step(toTop: max(0, end - CGFloat(step) * 37))
                try await reader.settle(3)
                if try self.check(reader, date) { shown += 1 } else { hidden += 1 }
            }
            XCTAssertGreaterThan(shown, 10, reader.name); XCTAssertGreaterThan(hidden, 2, reader.name)
        }
    }

    func testTheNewMessagesLineIsNotCovered() async throws {
        let server = server(count: 100, viewed: 53)
        try await read(server) { reader, date in
            XCTAssertEqual(reader.model.newMessagesPostID, 54, reader.name)
            XCTAssertTrue(try self.check(reader, date), reader.name + " opens below earlier messages of the same day")
            try await self.place(54, at: 40, reader)
            XCTAssertEqual(try self.top(reader).id, 54, reader.name)
            XCTAssertFalse(try self.check(reader, date), reader.name)
            try await self.place(54, at: 0, reader)
            XCTAssertTrue(try self.check(reader, date), reader.name)
        }
    }

    func testScrollingWithinADayDoesNotRedrawAndAnotherConversationStartsAgain() async throws {
        let server = server()
        server.rows[24] = [server.row(900, text: "Elsewhere").merging(["channel_id": 24, "create_at": Int(Self.noon(60).timeIntervalSince1970 * 1000)]) { _, new in new }]
        try await read(server) { reader, date in
            // Message 188 is in the middle of its day.
            try await self.place(188, at: 0, reader)
            let y = try reader.scroll.documentVisibleRect.minY
            let day = try XCTUnwrap(date.day, reader.name)
            var changes = 0
            let watch = date.objectWillChange.sink { changes += 1 }
            for move in [10, 40, 80, 60, 20, 0] { try await reader.step(toTop: y + CGFloat(move)); try await reader.settle(3) }
            XCTAssertEqual(changes, 0, reader.name); XCTAssertEqual(date.day, day, reader.name)
            watch.cancel()
            reader.model.selection = 24
            try await server.session.wait("other") { reader.model.posts.map(\.id) == [900] && !reader.model.loadingHistory }
            try await reader.settle()
            XCTAssertNil(date.day, reader.name + " still names a day of the other conversation")
        }
    }

    func testTheDateIsNeitherClickedNorSpokenAndIsReadableInBothStyles() async throws {
        for style in ChatAppearanceStyle.allCases {
            try await read(server(count: 66), style: style) { reader, date in
                try await self.place(42, at: 6, reader)
                XCTAssertTrue(try self.check(reader, date), reader.name)
                let text = reader.model.formattedDate(try XCTUnwrap(date.day).date, dateOnly: true)
                try reader.save("date-\(style.rawValue)")

                let scroll = try reader.scroll, visible = scroll.convert(scroll.bounds, to: nil)
                let point = NSPoint(x: visible.midX, y: visible.maxY - 15)
                let hit = try XCTUnwrap(reader.window.contentView?.hitTest(point), reader.name)
                XCTAssertTrue(hit === scroll || hit.isDescendant(of: scroll), "\(reader.name) \(type(of: hit))")

                var pending: [AnyObject] = [reader.host], seen = Set<ObjectIdentifier>(), spoken: [String] = []
                while let item = pending.popLast() {
                    guard seen.insert(ObjectIdentifier(item)).inserted else { continue }
                    let value: Any? = item.accessibilityValue?() ?? nil
                    spoken += [item.accessibilityLabel?(), value as? String].compactMap { $0 }
                    pending += (item.accessibilityChildren?() ?? []).map { $0 as AnyObject }
                }
                // An AppKit table lists its rows only when asked for them.
                if reader.name != "table" { XCTAssertTrue(spoken.contains { $0.contains("Message 44") }, reader.name) }
                XCTAssertFalse(spoken.contains(text), reader.name)

                // The next day's own line passes underneath.
                try await self.place(49, at: 58, reader)
                try reader.save("date-next-\(style.rawValue)")
            }
        }
    }

    func testTheLabelUsesTheChosenDateFormatAndDisappearsWithItsReader() async throws {
        let server = server(count: 30), model = try await model(server)
        defer { withExtendedLifetime(server) {} }
        model.selection = 23; model.loadSelection(); await model.historyTask?.value
        let date = NativeScrollingDate()
        date.show(20, messageTop: 0, model: model, reader: model.historyViewportToken)
        XCTAssertEqual(date.day?.date, Self.date(13), "The label and that day's line show the same time")
        date.show(20, messageTop: 0, model: model, reader: UUID())
        XCTAssertNil(date.day)
        date.show(13, messageTop: 40, model: model, reader: model.historyViewportToken); XCTAssertNil(date.day)
        date.show(13, messageTop: 0, model: model, reader: model.historyViewportToken); XCTAssertNotNil(date.day)
        date.show(nil, messageTop: 0, model: model, reader: model.historyViewportToken); XCTAssertNil(date.day)
    }
}
#endif
