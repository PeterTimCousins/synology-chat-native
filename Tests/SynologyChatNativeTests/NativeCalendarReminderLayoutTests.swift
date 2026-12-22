#if DEBUG
import AppKit
import SwiftUI
import XCTest
@testable import SynologyChatNative

@MainActor final class NativeCalendarReminderLayoutTests:XCTestCase {
    private final class State:ObservableObject { @Published var reminders:[ChatCalendarReminder] = [] }
    private struct Harness:View {
        @ObservedObject var state:State
        var body:some View {
            NativeCalendarReminderEditor(reminders:$state.reminders,start:Date(timeIntervalSince1970:1894701600))
                .padding(24).frame(width:560,alignment:.topLeading)
                .foregroundColor(NativeChatColors.text).background(NativeChatColors.canvas)
        }
    }
    func testActualEditorRendersMultipleRelativeAndAbsoluteRemindersAtFormWidth() async throws {
        _ = NSApplication.shared
        let state = State()
        var relative = ChatCalendarReminder();relative.amount = 12;relative.unit = .weeks;relative.reference = .end;relative.direction = .after
        var absolute = ChatCalendarReminder();absolute.kind = .absolute;absolute.date = Date(timeIntervalSince1970:1894615200)
        state.reminders = [relative,absolute]
        let host = NSHostingView(rootView:AnyView(EmptyView()))
        let window = NSWindow(contentRect:NSRect(x:-10000,y:-10000,width:560,height:460),styleMask:[],backing:.buffered,defer:false)
        window.isReleasedWhenClosed = false;window.contentView = host
        defer { host.rootView = AnyView(EmptyView());window.contentView = nil;window.close() }
        for (name,style,scheme):(String,ChatAppearanceStyle,ColorScheme) in [("dark",.dark,.dark),("light",.light,.light)] {
            host.rootView = AnyView(Harness(state:state).environment(\.nativeChatStyle,style).environment(\.colorScheme,scheme).environment(\.timeZone,TimeZone(identifier:"America/New_York")!))
            for _ in 0..<12 { try await Task.sleep(nanoseconds:15_000_000);host.layoutSubtreeIfNeeded();host.displayIfNeeded() }
            XCTAssertFalse(window.isVisible)
            XCTAssertLessThanOrEqual(host.fittingSize.width,560)
            XCTAssertGreaterThan(host.fittingSize.height,200)
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in:host.bounds));host.cacheDisplay(in:host.bounds,to:bitmap)
            if let directory = ProcessInfo.processInfo.environment["NATIVE_CALENDAR_REMINDER_EVIDENCE"] {
                let path = URL(fileURLWithPath:directory,isDirectory:true)
                try FileManager.default.createDirectory(at:path,withIntermediateDirectories:true)
                try XCTUnwrap(bitmap.representation(using:.png,properties:[:])).write(to:path.appendingPathComponent("calendar-reminders-"+name+".png"))
            }
        }
        XCTAssertEqual(state.reminders.map(\.id),[relative.id,absolute.id]);XCTAssertEqual(state.reminders[0].amount,12)
    }
}
#endif
