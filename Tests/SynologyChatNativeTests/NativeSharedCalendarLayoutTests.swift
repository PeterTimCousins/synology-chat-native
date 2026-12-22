#if DEBUG
import AppKit
import SwiftUI
import XCTest
@testable import SynologyChatNative

@MainActor final class NativeSharedCalendarLayoutTests:XCTestCase {
    func testActualSharedCalendarFormRendersReviewAtFormWidthWithoutWrites() async throws {
        let model = try await NativeTimelineChecks.makeModel(calendarOptions:true)
        defer { model.signOutLocally() }
        let post = try XCTUnwrap(model.posts.first { $0.id == 1003 }),parent = model.draft
        let options = try await model.loadCalendarEventOptions(for:post,includeShared:true)
        let shared = try XCTUnwrap(options.calendars.first { options.reviewRequiredCalendarIDs.contains($0.id) })
        XCTAssertEqual(options.reviewRequiredCalendarIDs,["synthetic-shared-alias"])
        let date = Date(timeIntervalSince1970:1894701600)
        var draft = ChatCalendarDraft(calendarID:shared.id,title:"Synthetic team review — café 😀",start:date,end:date.addingTimeInterval(3600),allDay:false,timeZoneID:"Europe/London")
        draft.location = "Synthetic meeting room";draft.notes = "Synthetic notes retained while choosing a calendar."
        for (name,style,reviewed):(String,ChatAppearanceStyle,Bool) in [("dark-unreviewed",.dark,false),("light-reviewed",.light,true)] {
            let view = NativeCalendarEventView.fixture(model:model,post:post,detected:.init(date:date,allDay:false,text:"15 January 2030"),options:options,draft:draft,reviewed:reviewed)
            let host = NSHostingView(rootView:view.environment(\.nativeChatStyle,style).environment(\.colorScheme,style.colorScheme).preferredColorScheme(style.colorScheme))
            let window = NSWindow(contentRect:NSRect(x:-10000,y:-10000,width:560,height:760),styleMask:[],backing:.buffered,defer:false)
            window.isReleasedWhenClosed = false;window.contentView = host
            defer { window.contentView = nil;window.close() }
            host.appearance = NSAppearance(named:style == .dark ? .darkAqua : .aqua)
            host.frame = NSRect(x:0,y:0,width:560,height:760)
            for _ in 0..<8 { try await Task.sleep(nanoseconds:15_000_000);host.layoutSubtreeIfNeeded() }
            XCTAssertFalse(window.isVisible);XCTAssertLessThanOrEqual(host.fittingSize.width,560)
            XCTAssertLessThanOrEqual(host.fittingSize.height,800)
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in:host.bounds));host.cacheDisplay(in:host.bounds,to:bitmap)
            let png = try XCTUnwrap(bitmap.representation(using:.png,properties:[:]))
            XCTAssertGreaterThan(png.count,1000)
            if let folder = ProcessInfo.processInfo.environment["NATIVE_SHARED_CALENDAR_EVIDENCE"] {
                let directory = URL(fileURLWithPath:folder,isDirectory:true)
                try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
                try png.write(to:directory.appendingPathComponent(name+".png"),options:.withoutOverwriting)
            }
        }
        XCTAssertEqual(model.draft,parent);XCTAssertTrue(model.uncertainCalendarPosts.isEmpty)
        let actions = NativeTimelineChecks.safeActionSnapshot()
        XCTAssertEqual(actions["mutation_attempts"] as? Int,0)
    }
}
#endif
