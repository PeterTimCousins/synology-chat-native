#if DEBUG
import AppKit
import SwiftUI
import XCTest
@testable import SynologyChatNative

@MainActor final class NativeCalendarAttendeeLayoutTests:XCTestCase {
    private final class State:ObservableObject {
        @Published var attendees:[ChatCalendarAttendee] = []
        @Published var email = ""
    }
    private struct Editor:View {
        @ObservedObject var state:State
        let people:[ChatCalendarInvitee]
        var body:some View {
            NativeCalendarAttendeeEditor(attendees:$state.attendees,people:people,email:$state.email).padding(24).frame(width:560)
                .foregroundColor(NativeChatColors.text).background(NativeChatColors.canvas)
        }
    }
    private func controls(_ view:NSView)->[NSControl] { (view as? NSControl).map { [$0] } ?? view.subviews.flatMap(controls) }
    private func scrolls(_ view:NSView)->[NSScrollView] { (view as? NSScrollView).map { [$0] } ?? view.subviews.flatMap(scrolls) }
    func testActualAttendeeEditorAndReviewedFormFitWithNoSyntheticWrites() async throws {
        let model = try await NativeTimelineChecks.makeModel(calendarOptions:true)
        defer { model.signOutLocally() }
        let post = try XCTUnwrap(model.posts.first { $0.id == 1003 }),parent = model.draft
        let options = try await model.loadCalendarEventOptions(for:post),person = try XCTUnwrap(options.invitees.first)
        let state = State();state.attendees = [person.attendee,try .email("synthetic.external@example.invalid")]
        state.email = "pending@example.invalid"
        let date = Date(timeIntervalSince1970:1894701600)
        var draft = ChatCalendarDraft(calendarID:options.calendars[0].id,title:"Synthetic invitation review — café 😀",start:date,end:date.addingTimeInterval(3600),allDay:false,timeZoneID:"Europe/London")
        draft.attendees = state.attendees
        for (name,style,form,reviewed):(String,ChatAppearanceStyle,Bool,Bool) in [("dark-editor",.dark,false,false),("light-editor",.light,false,false),("dark-unreviewed-form",.dark,true,false),("light-reviewed-form",.light,true,true),("dark-pending-email-form",.dark,true,true)] {
            let root:AnyView
            if form { root = AnyView(NativeCalendarEventView.fixture(model:model,post:post,detected:.init(date:date,allDay:false,text:"15 January 2030"),options:options,draft:draft,reviewed:false,invitationsReviewed:reviewed,pendingEmail:name == "dark-pending-email-form" ? "pending@example.invalid" : "")) }
            else { root = AnyView(Editor(state:state,people:options.invitees)) }
            let host = NSHostingView(rootView:root.environment(\.nativeChatStyle,style).environment(\.colorScheme,style.colorScheme).preferredColorScheme(style.colorScheme))
            let window = NSWindow(contentRect:NSRect(x:-10000,y:-10000,width:560,height:form ? 740 : 400),styleMask:[],backing:.buffered,defer:false)
            window.isReleasedWhenClosed = false;window.contentView = host
            defer { window.contentView = nil;window.close() }
            host.appearance = NSAppearance(named:style == .dark ? .darkAqua : .aqua);window.appearance = host.appearance
            host.frame = NSRect(x:0,y:0,width:560,height:form ? 740 : 400)
            for _ in 0..<8 { try await Task.sleep(nanoseconds:15_000_000);host.layoutSubtreeIfNeeded() }
            if form,let scroll = scrolls(host).first(where:{ $0.contentView.bounds.height > 300 }),let document = scroll.documentView {
                let maximum = max(0,document.bounds.height-scroll.contentView.bounds.height)
                scroll.contentView.scroll(to:NSPoint(x:0,y:document.isFlipped ? maximum : 0));scroll.reflectScrolledClipView(scroll.contentView)
                for _ in 0..<4 { try await Task.sleep(nanoseconds:15_000_000);host.layoutSubtreeIfNeeded() }
            }
            XCTAssertFalse(window.isVisible);XCTAssertLessThanOrEqual(host.fittingSize.width,560);XCTAssertLessThanOrEqual(host.fittingSize.height,800)
            if let folder = ProcessInfo.processInfo.environment["NATIVE_CALENDAR_ATTENDEE_EVIDENCE"] {
                let directory = URL(fileURLWithPath:folder,isDirectory:true);try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
                let popupData = controls(host).compactMap { $0 as? NSPopUpButton }.map { button -> [String:Any] in
                    ["title":button.title,"appearance":button.effectiveAppearance.name.rawValue,"enabled":button.isEnabled,"bordered":button.isBordered,"frame":NSStringFromRect(button.frame),"attributed_color":button.attributedTitle.length > 0 ? String(describing:button.attributedTitle.attribute(.foregroundColor,at:0,effectiveRange:nil)) : "none"]
                }
                try JSONSerialization.data(withJSONObject:popupData,options:[.prettyPrinted,.sortedKeys]).write(to:directory.appendingPathComponent(name+"-controls.json"),options:.withoutOverwriting)
            }
            let popups = controls(host).compactMap { $0 as? NSPopUpButton }
            // macOS 27 draws SwiftUI menu pickers without an AppKit control, using the host's appearance.
            XCTAssertEqual(host.effectiveAppearance.bestMatch(from:[.aqua,.darkAqua]),style == .light ? .aqua : .darkAqua)
            if #unavailable(macOS 27.0) { XCTAssertFalse(popups.isEmpty) }
            if form, !popups.isEmpty { XCTAssertTrue(popups.contains { $0.title == "Never" && $0.isEnabled }) }
            for popup in popups {
                XCTAssertEqual(popup.effectiveAppearance.bestMatch(from:[.aqua,.darkAqua]),style == .light ? .aqua : .darkAqua,"Native popup \(popup.title) must match the form's SwiftUI color scheme")
            }
            for control in controls(host) { control.needsDisplay = true;control.displayIfNeeded() }
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in:host.bounds))
            host.effectiveAppearance.performAsCurrentDrawingAppearance { host.cacheDisplay(in:host.bounds,to:bitmap) }
            let png = try XCTUnwrap(bitmap.representation(using:.png,properties:[:]))
            XCTAssertGreaterThan(png.count,1000)
            if let folder = ProcessInfo.processInfo.environment["NATIVE_CALENDAR_ATTENDEE_EVIDENCE"] {
                let directory = URL(fileURLWithPath:folder,isDirectory:true);try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
                try png.write(to:directory.appendingPathComponent(name+".png"),options:.withoutOverwriting)
            }
        }
        XCTAssertEqual(state.attendees,draft.attendees);XCTAssertEqual(state.email,"pending@example.invalid");XCTAssertEqual(model.draft,parent)
        XCTAssertTrue(model.uncertainCalendarPosts.isEmpty);XCTAssertEqual(NativeTimelineChecks.safeActionSnapshot()["mutation_attempts"] as? Int,0)
    }
}
#endif
