import SwiftUI

struct NativeHistoryArchiveActionView:View {
    @ObservedObject var model:NativeChatPreviewModel
    let channelID:Int64
    @Environment(\.dismiss) private var dismiss
    @State private var preparation:ChatHistoryArchivePreparation?
    @State private var archived:ChatHistoryArchived?
    @State private var busy = false
    @State private var confirm = false
    @State private var failure:String?
    @State private var task:Task<Void,Never>?
    @State private var generation = -1
    @State private var submitting = false
    private var pending:Bool { model.pendingHistoryArchives[channelID] != nil && !submitting }
    private var reviewedChannel:ChatChannel? { preparation?.channel ?? model.pendingHistoryArchives[channelID]?.channel }
    var body:some View {
        VStack(alignment:.leading,spacing:18) {
            HStack {
                Label("Archive channel history",systemImage:"archivebox").labelStyle(NativeDialogTitleStyle()).nativeDialogTitle()
                Spacer()
                NativeCloseButton { dismiss() }.disabled(busy).keyboardShortcut(.cancelAction)
            }
            if let archived,archived.archive == nil {
                Label("History archived",systemImage:"checkmark.circle.fill").foregroundColor(NativeChatColors.success)
                Text("The messages have left the channel. Their archive is not listed yet; look in Archive history in a moment.").fixedSize(horizontal:false,vertical:true)
            } else if let receipt = archived?.archive {
                Label("History archived",systemImage:"checkmark.circle.fill").foregroundColor(NativeChatColors.success)
                Text("The server confirmed a new archive for “\(receipt.props.channel.name)”. The channel remains open for new messages.")
                if receipt.props.channel.encrypted { Text("This archive is encrypted. Unlock it in archive history with your Chat encryption password.").foregroundColor(NativeChatColors.muted).fixedSize(horizontal:false,vertical:true) }
                Button("Browse archive history") { model.showArchives(for:receipt) }
            } else {
                Text(reviewedChannel.map { pending ? "Unconfirmed history archive for “\(model.title($0))”." : "Archive the current history of “\(model.title($0))”?" } ?? "Review the channel before archiving.").font(.nativeHeading)
                Text("Current messages and files move into read-only Archive history for channel members. The channel stays open. Your unsent draft stays here. This client cannot move archived history back into the live channel.").foregroundColor(NativeChatColors.muted)
                if model.hasUnsentThreadReply(in:channelID) { Text("An unsent thread reply cannot be sent after its thread is archived. You can copy it afterwards.").foregroundColor(NativeChatColors.warning).fixedSize(horizontal:false,vertical:true) }
                if reviewedChannel?.encrypted == true { Text("This channel is encrypted. Members need their encryption password to read the archive.").foregroundColor(NativeChatColors.muted).fixedSize(horizontal:false,vertical:true) }
                if pending { Text("A previous request is still unconfirmed. Check its status before taking further action.").foregroundColor(NativeChatColors.warning) }
                if pending { NativeClearWarningButton { try model.acknowledgeHistoryArchive(channelID:channelID);run() }.disabled(busy) }
                HStack {
                    Button(pending ? "Check archive status" : "Refresh review") { run(check:pending) }.disabled(busy)
                    Spacer()
                    if !pending { Button("Archive history…") { confirm = true }.disabled(busy || preparation == nil || preparation.map { !model.canArchiveHistory($0.channel) } == true) }
                }
            }
            if busy { ProgressView(submitting ? "Archiving history…" : "Checking archive history…") }
            if let failure { Text(failure).font(.nativeInterface).foregroundColor(NativeChatColors.warning).textSelection(.enabled) }
        }.padding(20).frame(width:570).foregroundColor(NativeChatColors.text).background(NativeChatColors.canvas).nativeChatAppearance().tint(NativeChatColors.accent).interactiveDismissDisabled(busy)
            .onAppear { generation = model.accountGeneration;run(check:pending) }
            .onDisappear { task?.cancel() }
            .onChange(of:model.accountGeneration) { if $0 != generation { dismiss() } }
            .onChange(of:model.connected) { if !$0 { dismiss() } }
            .alert("Archive this channel’s history?",isPresented:$confirm) {
                Button("Cancel",role:.cancel) { }
                Button("Archive history",role:.destructive) { run(archive:true) }
            } message: { Text("All current messages and files in this private channel will move to read-only Archive history for its members. The channel stays open. This client has no restore action.") }
    }
    private func run(check:Bool = false,archive:Bool = false) {
        guard !busy else { return };busy = true;submitting = archive;failure = nil
        task = Task { @MainActor in
            defer { busy = false;submitting = false }
            do {
                if check { archived = try await model.checkHistoryArchive(channelID:channelID) }
                else if archive,let preparation { archived = try await model.archiveHistory(preparation) }
                else { preparation = try await model.prepareHistoryArchive(channelID:channelID) }
            } catch is CancellationError { }
            catch { preparation = nil;failure = error.localizedDescription }
        }
    }
}
