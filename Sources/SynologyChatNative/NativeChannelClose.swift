import SwiftUI

struct NativeChannelCloseView:View {
    @ObservedObject var model:NativeChatPreviewModel
    let channel:ChatChannel
    @Environment(\.dismiss) private var dismiss
    @State private var preparation:ChatChannelClosePreparation?
    @State private var closed:ChatChannelClosed?
    @State private var understood = false
    @State private var busy = false
    @State private var failure:String?
    @State private var task:Task<Void,Never>?
    @State private var generation = -1
    @State private var submitting = false
    /// The conversation is gone after closing, and its name with it.
    @State private var title = ""
    private var pending:Bool { model.pendingChannelClosures[channel.id] != nil && !submitting }
    private var isConversation:Bool { channel.type == "anonymous" }
    private var closeTitle:String { NativeLocalizedStrings.text(isConversation ? "Close conversation" : "Close channel") }
    var body:some View {
        VStack(alignment:.leading,spacing:18) {
            HStack {
                Text(closed == nil ? closeTitle : NativeLocalizedStrings.text(isConversation ? "Conversation closed" : "Channel closed")).nativeDialogTitle()
                Spacer()
                NativeCloseButton { dismiss() }.disabled(busy).keyboardShortcut(.cancelAction)
            }
            Text(closed == nil ? model.title(preparation?.channel ?? channel) : title).font(.nativeHeading).textSelection(.enabled)
            if let closed,closed.archive == nil {
                Label(isConversation ? "Conversation closed" : "Channel closed",systemImage:"checkmark.circle.fill").foregroundColor(NativeChatColors.success)
                Text("There were no messages to archive, or their archive is not ready yet. Earlier archives stay in Archive history.")
            } else if let receipt = closed?.archive {
                Label("Closed and archived",systemImage:"checkmark.circle.fill").foregroundColor(NativeChatColors.success)
                Text(NativeLocalizedStrings.text(isConversation ? "The server confirmed that this conversation is no longer listed and its closed history is archived." : "The server confirmed that this channel is no longer listed and its closed history is archived."))
                if channel.encrypted { Text("This archive is encrypted. Unlock it in archive history with your Chat encryption password.").foregroundColor(NativeChatColors.warning) }
                Button("Browse archive history") { model.showArchives(for:receipt) }
            } else {
                Text(NativeLocalizedStrings.text(isConversation ? "Closing removes this conversation for its members and archives its messages. This operation cannot be undone." : "Closing removes this channel for its members and archives its messages. This operation cannot be undone.")).foregroundColor(NativeChatColors.muted)
                if pending {
                    Text("A close request is unconfirmed. Check its status before taking further action.").foregroundColor(NativeChatColors.warning)
                    Button("Check close status") { run(check:true) }.disabled(busy)
                    NativeClearWarningButton { try model.acknowledgeChannelClose(channelID:channel.id);run() }.disabled(busy)
                } else {
                    Toggle(NativeLocalizedStrings.text(isConversation ? "I understand this conversation will be closed." : "I understand this channel will be closed."),isOn:$understood).toggleStyle(.checkbox).disabled(busy || preparation == nil)
                    HStack {
                        Button("Refresh review") { run() }.disabled(busy)
                        Spacer()
                        Button("Cancel") { dismiss() }.disabled(busy)
                        Button(closeTitle,role:.destructive) { run(close:true) }
                            .disabled(!understood || busy || preparation == nil || preparation.map { !model.canCloseChannel($0.channel) } == true)
                    }
                }
            }
            let unsent = model.unsentDrafts(in:channel.id)
            if !unsent.isEmpty {
                Text("Unsent draft — copy it before leaving this screen.").font(.nativeHeading)
                ScrollView { Text(verbatim:unsent.map { ChatMentions.named($0,names:model.mentionNames) }.joined(separator:"\n\n")).textSelection(.enabled).frame(maxWidth:.infinity,alignment:.leading) }.frame(maxHeight:100).padding(10).background(NativeChatColors.surface).clipShape(RoundedRectangle(cornerRadius:8))
            }
            if busy { ProgressView(submitting ? NativeLocalizedStrings.text("Closing…") : NativeLocalizedStrings.text(isConversation ? "Checking conversation status…" : "Checking channel status…")) }
            if let failure { Text(failure).font(.nativeInterface).foregroundColor(NativeChatColors.warning).textSelection(.enabled) }
        }.padding(20).frame(width:590).foregroundColor(NativeChatColors.text).background(NativeChatColors.canvas).nativeChatAppearance().tint(NativeChatColors.accent).interactiveDismissDisabled(busy)
            .onAppear { generation = model.accountGeneration;title = model.title(channel);run(check:pending) }
            .onDisappear { task?.cancel() }
            .onChange(of:model.accountGeneration) { if $0 != generation { dismiss() } }
            .onChange(of:model.connected) { if !$0 { dismiss() } }
    }
    private func run(check:Bool = false,close:Bool = false) {
        guard !busy else { return };busy = true;submitting = close;failure = nil
        task = Task { @MainActor in
            defer { busy = false;submitting = false }
            do {
                if check { closed = try await model.checkChannelClose(channelID:channel.id) }
                else if close,let preparation { closed = try await model.closeChannel(preparation) }
                else { understood = false;preparation = try await model.prepareChannelClose(channelID:channel.id);title = model.title(preparation?.channel ?? channel) }
            } catch is CancellationError { }
            catch { preparation = nil;understood = false;failure = error.localizedDescription }
        }
    }
}
