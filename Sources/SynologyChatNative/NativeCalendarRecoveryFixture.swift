#if DEBUG
import AppKit
import SwiftUI

/// Isolated real recovery view with metadata-only synthetic uncertainty. Calendar
/// reads are local; no event mutation endpoint is provided by this transport.
@MainActor enum NativeCalendarRecoveryFixture {
    private static var controller: CalendarRecoveryWindow?
    static func present() {
        guard NativeChatAppConfiguration.standalone, NativeChatAppConfiguration.allowsOfficialSessionImport else { return }
        Task {
            controller?.close()
            do {
                let journal = ChatCalendarCreationJournal()
                let model = try await NativeTimelineChecks.makeModel(calendarJournal: journal, calendarOptions: true)
                guard let post = model.posts.first(where: { $0.id == 1003 }) else { throw ChatAPIError.invalidResponse }
                try journal.remember(.init(post: post)); model.refreshCalendarCreationRecovery()
                let window = NSWindow(contentRect: NSRect(x:0,y:0,width:680,height:500), styleMask:[.titled,.closable], backing:.buffered,defer:false)
                window.title = "Calendar recovery fixture — synthetic account only"; window.isReleasedWhenClosed = false
                window.contentViewController = NSHostingController(rootView: CalendarRecoveryControls(model:model,post:post))
                window.center(); controller = CalendarRecoveryWindow(window:window,model:model)
                controller?.showWindow(nil); window.makeKeyAndOrderFront(nil)
            } catch { NSSound.beep() }
        }
    }
}
@MainActor private struct CalendarRecoveryControls: View {
    @ObservedObject var model: NativeChatPreviewModel
    let post: ChatPost
    @State private var showing = true
    @State private var actions = ""
    @State private var quitting = false
    var body: some View {
        Group {
            if quitting { Color.clear }
            else { controls }
        }.onReceive(NotificationCenter.default.publisher(for:NativeApplicationQuit.confirmedNotification)) { _ in
            showing = false
            quitting = true
        }
    }
    private var controls: some View {
        VStack(alignment:.leading,spacing:18) {
            Text("Synthetic Calendar recovery").font(.title2)
            Text("Local responses only. Calendar creation endpoints are unavailable.")
            Text(model.uncertainCalendarPosts.contains(post.id) ? "Saved request pending" : "Saved request cleared")
            Button("Open Calendar review") { showing = true }
            Button("Inspect synthetic actions") {
                let data = try? JSONSerialization.data(withJSONObject:NativeTimelineChecks.safeActionSnapshot(),options:[.sortedKeys])
                actions = data.map { String(decoding:$0,as:UTF8.self) } ?? "Unavailable"
            }
            Text(actions).textSelection(.enabled)
        }.padding(24).frame(maxWidth:.infinity,maxHeight:.infinity,alignment:.topLeading)
            .sheet(isPresented:$showing) {
                NativeCalendarEventView(model:model,post:post,detected:.init(date:Date(timeIntervalSince1970:1894701600),allDay:false,text:"15 January 2030 at 10:00"))
            }
    }
}
@MainActor private final class CalendarRecoveryWindow: NSWindowController, NSWindowDelegate {
    let model: NativeChatPreviewModel
    init(window:NSWindow,model:NativeChatPreviewModel) { self.model = model;super.init(window:window);window.delegate = self }
    required init?(coder:NSCoder) { fatalError("Not supported") }
    func windowWillClose(_ notification:Notification) { model.signOutLocally() }
}
#endif
