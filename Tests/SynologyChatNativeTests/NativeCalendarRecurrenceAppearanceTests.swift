#if DEBUG
import AppKit
import SwiftUI
import XCTest
@testable import SynologyChatNative

@MainActor final class NativeCalendarRecurrenceAppearanceTests:XCTestCase {
    private final class State:ObservableObject { @Published var recurrence = ChatCalendarRecurrence() }
    private struct AppKitPopup:NSViewRepresentable {
        func makeNSView(context:Context)->NSPopUpButton {
            let view = NSPopUpButton(frame:NSRect(x:0,y:0,width:200,height:28),pullsDown:false)
            view.addItems(withTitles:["Never","Daily"]);view.selectItem(at:0);return view
        }
        func updateNSView(_ view:NSPopUpButton,context:Context) { }
    }
    private struct Content:View {
        @ObservedObject var state:State
        var body:some View {
            VStack(alignment:.leading,spacing:20) {
                Text("Stock SwiftUI picker").font(.headline)
                Picker("Repeat",selection:$state.recurrence.frequency) {
                    ForEach(ChatCalendarRecurrence.Frequency.allCases) { Text($0.title).tag($0) }
                }
                Text("Actual recurrence editor").font(.headline)
                NativeCalendarRecurrenceEditor(value:$state.recurrence,start:Date(timeIntervalSince1970:1894701600),cutoffStart:Date(timeIntervalSince1970:1894701600))
                Text("Bare AppKit popup").font(.headline)
                AppKitPopup().frame(width:220,height:28)
            }.padding(24).frame(width:560,alignment:.leading).foregroundColor(NativeChatColors.text).background(NativeChatColors.canvas)
        }
    }
    private func controls(_ view:NSView)->[NSControl] { (view as? NSControl).map { [$0] } ?? view.subviews.flatMap(controls) }
    func testPairedStockActualAndAppKitPickersInBothAppearancesWithoutVisibleWindow() async throws {
        guard ProcessInfo.processInfo.environment["NATIVE_CALENDAR_APPEARANCE_EVIDENCE"] != nil else { throw XCTSkip("Optional paired appearance diagnostic; set NATIVE_CALENDAR_APPEARANCE_EVIDENCE to render it.") }
        _ = NSApplication.shared
        let state = State()
        var diagnostics:[[String:Any]] = []
        for (name,style):(String,ChatAppearanceStyle) in [("light",.light),("dark",.dark)] {
            let host = NSHostingView(rootView:Content(state:state).environment(\.nativeChatStyle,style).environment(\.colorScheme,style.colorScheme).preferredColorScheme(style.colorScheme))
            let window = NSWindow(contentRect:NSRect(x:-10000,y:-10000,width:560,height:400),styleMask:[],backing:.buffered,defer:false)
            window.isReleasedWhenClosed = false;window.contentView = host;window.appearance = NSAppearance(named:style == .dark ? .darkAqua : .aqua);host.appearance = window.appearance
            defer { window.contentView = nil;window.close() }
            host.frame = NSRect(x:0,y:0,width:560,height:400)
            for _ in 0..<10 { try await Task.sleep(nanoseconds:20_000_000);host.layoutSubtreeIfNeeded();host.displayIfNeeded() }
            XCTAssertFalse(window.isVisible);XCTAssertEqual(state.recurrence.frequency,.none)
            let popups = controls(host).compactMap { $0 as? NSPopUpButton }
            XCTAssertEqual(popups.count,3)
            for popup in popups {
                XCTAssertEqual(popup.title,"Never")
                XCTAssertTrue(popup.isEnabled)
                XCTAssertEqual(popup.effectiveAppearance.bestMatch(from:[.aqua,.darkAqua]),style == .light ? .aqua : .darkAqua)
            }
            diagnostics += controls(host).map { control in
                var info:[String:Any] = ["appearance":name,"class":String(describing:type(of:control)),"effective_appearance":control.effectiveAppearance.name.rawValue,"enabled":control.isEnabled,"frame":NSStringFromRect(control.frame),"value":control.stringValue]
                if let button = control as? NSButton {
                    info["title"] = button.title;info["bordered"] = button.isBordered;info["tint"] = String(describing:button.contentTintColor)
                    if button.attributedTitle.length > 0 { info["attributed_color"] = String(describing:button.attributedTitle.attribute(.foregroundColor,at:0,effectiveRange:nil)) }
                }
                return info
            }
            if let folder = ProcessInfo.processInfo.environment["NATIVE_CALENDAR_APPEARANCE_EVIDENCE"] {
                let directory = URL(fileURLWithPath:folder,isDirectory:true);try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
                let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in:host.bounds))
                host.effectiveAppearance.performAsCurrentDrawingAppearance { host.cacheDisplay(in:host.bounds,to:bitmap) }
                try XCTUnwrap(bitmap.representation(using:.png,properties:[:])).write(to:directory.appendingPathComponent(name+".png"),options:.withoutOverwriting)
            }
        }
        if let folder = ProcessInfo.processInfo.environment["NATIVE_CALENDAR_APPEARANCE_EVIDENCE"] {
            try JSONSerialization.data(withJSONObject:diagnostics,options:[.prettyPrinted,.sortedKeys]).write(to:URL(fileURLWithPath:folder).appendingPathComponent("controls.json"),options:.withoutOverwriting)
        }
    }
}
#endif
