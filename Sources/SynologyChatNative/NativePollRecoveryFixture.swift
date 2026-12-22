#if DEBUG
import AppKit
import SwiftUI

@MainActor enum NativePollRecoveryFixture {
    private static var controller:Controller?
    static func present() {
        guard NativeChatAppConfiguration.standalone,NativeChatAppConfiguration.allowsOfficialSessionImport else { return }
        controller?.close()
        Task {
            let directory = URL(fileURLWithPath:"/private/tmp/native-channel-invitation-fixture.poll-recovery-"+UUID().uuidString)
            do {
                let journal = ChatPollCreationJournal(directory:directory.appendingPathComponent("poll-receipts"))
                let (model,backend) = try await NativeChannelInvitationUIFixture.makeModel(directory:directory,unlock:false,pollJournal:journal,configure:{ $0.encrypted = false })
                var draft = ChatPollDraft();draft.question = "Which synthetic proposal should we review?";draft.choices = [.init(text:"Engineering"),.init(text:"Design")]
                model.pollDrafts[23] = draft;model.draft = "Unsent synthetic parent draft 😀"
                try journal.remember(ChatPollCreationIntent(channelID:23));try model.refreshPollCreationRecovery(channelID:23)
                let window = NSWindow(contentRect:NSRect(x:0,y:0,width:760,height:540),styleMask:[.titled,.closable,.resizable],backing:.buffered,defer:false)
                window.isReleasedWhenClosed = false;window.title = "Poll recovery checks — synthetic only"
                window.contentView = NSHostingView(rootView:Root(model:model,backend:backend,journal:journal));window.center()
                controller = Controller(window:window,model:model,directory:directory);controller?.showWindow(nil);window.makeKeyAndOrderFront(nil)
            } catch { try? FileManager.default.removeItem(at:directory);NSSound.beep() }
        }
    }
    private final class Controller:NSWindowController,NSWindowDelegate {
        let model:NativeChatPreviewModel,directory:URL
        private var terminationObserver:NSObjectProtocol?
        init(window:NSWindow,model:NativeChatPreviewModel,directory:URL) {
            self.model = model;self.directory = directory;super.init(window:window);window.delegate = self
            terminationObserver = NotificationCenter.default.addObserver(forName:NSApplication.willTerminateNotification,object:nil,queue:.main) { _ in
                model.signOutLocally();try? FileManager.default.removeItem(at:directory)
            }
        }
        deinit { if let terminationObserver { NotificationCenter.default.removeObserver(terminationObserver) } }
        required init?(coder:NSCoder) { fatalError("Not supported") }
        func windowWillClose(_ notification:Notification) { model.signOutLocally();try? FileManager.default.removeItem(at:directory) }
    }
    private struct Root:View {
        @ObservedObject var model:NativeChatPreviewModel
        let backend:InvitationIntegrationBackend
        let journal:ChatPollCreationJournal
        @State private var showPoll = false
        @State private var quitting = false
        var body:some View {
            Group {
                if quitting { Color.clear }
                else {
                    VStack(alignment:.leading,spacing:18) {
                        Text("Poll recovery checks").font(.title2.bold())
                        Text("Synthetic account and seeded uncertain attempt only. No real sign-in or NAS requests.")
                        Text(model.pendingPollCreations[23] == nil ? "Local protection: cleared" : "Local protection: retained")
                        Text("Parent draft: " + model.draft)
                        Button("Open poll editor") { showPoll = true }
                        Button("Seed another uncertain attempt") {
                            do { try journal.remember(ChatPollCreationIntent(channelID:23));try model.refreshPollCreationRecovery(channelID:23) } catch { NSSound.beep() }
                        }.disabled(model.pendingPollCreations[23] != nil)
                        Button("Inspect synthetic writes") {
                            let alert = NSAlert();alert.messageText = "Synthetic write count"
                            alert.informativeText = "Channel creates: \(backend.creates.count). Invitations: \(backend.invites.count). Poll creation endpoint is unavailable in this read-only fixture."
                            alert.runModal()
                        }
                        Spacer()
                        Button("Quit") { NSApplication.shared.terminate(nil) }
                    }.padding(24).frame(minWidth:700,minHeight:480).foregroundColor(NativeChatColors.text).background(NativeChatColors.canvas).preferredColorScheme(.dark)
                        .modifier(NativePollCreationSheet(model: model, isPresented: $showPoll, channelID: 23))
                }
            }.onReceive(NotificationCenter.default.publisher(for:NativeApplicationQuit.confirmedNotification)) { _ in quitting = true }
        }
    }
}
#endif
