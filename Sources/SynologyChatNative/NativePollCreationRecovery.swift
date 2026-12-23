import SwiftUI

struct NativePollCreationReview:Equatable,Identifiable {
    struct Item:Equatable,Identifiable {
        let id:Int64
        let question:String
        let poll:ChatPoll?
        let filename:String?
        init(_ post:ChatPost) { id = post.id;question = post.message;poll = post.props?.vote;filename = post.file_props?.name }
    }
    let accountGeneration:Int
    let record:ChatPollCreationIntent
    let polls:[Item]
    var id:UUID { record.operationID }
}

struct NativePollCreationRecoveryView:View {
    @ObservedObject var model:NativeChatPreviewModel
    let channelID:Int64
    @Environment(\.dismiss) private var dismiss
    @State private var review:NativePollCreationReview?
    @State private var confirming:NativePollCreationReview?
    @State private var failure:String?
    @State private var busy = false
    @State private var task:Task<Void,Never>?
    #if DEBUG
    static func fixture(model:NativeChatPreviewModel,channelID:Int64,review:NativePollCreationReview)->Self {
        var view = Self(model:model,channelID:channelID);view._review = State(initialValue:review);return view
    }
    #endif
    var body:some View {
        VStack(alignment:.leading,spacing:16) {
            Text("Review poll attempt").nativeDialogTitle()
            Text("This check only reads recent conversation history. It does not create, retry, change or delete a poll.").font(.nativeInterface).foregroundColor(NativeChatColors.muted)
            ScrollView {
                VStack(alignment:.leading,spacing:12) {
                    if let review {
                        Text("Attempted \(model.formattedDate(Date(timeIntervalSince1970:review.record.createdAt)))").font(.nativeInterface)
                        Text("Your polls in the latest 30 messages").font(.nativeHeading)
                        ForEach(review.polls) { poll in
                            VStack(alignment:.leading,spacing:6) {
                                Text(poll.question).font(.nativeHeading).textSelection(.enabled)
                                if let filename = poll.filename { Label(filename,systemImage:"paperclip") }
                            }.padding(12).frame(maxWidth:.infinity,alignment:.leading).background(NativeChatColors.surface).clipShape(RoundedRectangle(cornerRadius:12))
                        }
                        if review.polls.isEmpty { Text("No poll of yours appears in this page. It may be older or removed; absence does not prove that the attempt failed.") }
                    } else if busy { ProgressView("Checking recent polls…") }
                    if let failure { Text(failure).foregroundColor(NativeChatColors.warning) }
                }.frame(maxWidth:.infinity,alignment:.leading)
            }
            Text("Check the conversation before allowing another attempt. Recent polls cannot prove which request created them. Clearing protection could allow a duplicate poll.").font(.nativeInterface).foregroundColor(NativeChatColors.warning)
            HStack {
                Button("Refresh") { load() }.buttonStyle(NativeDialogButtonStyle()).disabled(busy)
                Spacer()
                Button("Keep protection") { dismiss() }.keyboardShortcut(.cancelAction).disabled(busy)
                Button("I checked the conversation…") { confirming = review }.disabled(review == nil || busy)
            }.buttonStyle(NativeToolbarButtonStyle())
        }.padding(20).frame(width:680,height:540).foregroundColor(NativeChatColors.text).background(NativeChatColors.canvas).nativeChatAppearance()
            .interactiveDismissDisabled(busy)
            .onAppear { if review == nil { load() } }.onDisappear { task?.cancel() }
            .alert("Allow another poll attempt?",isPresented:Binding(get:{ confirming != nil },set:{ if !$0 { confirming = nil } }),presenting:confirming) { captured in
                Button("Keep protection",role:.cancel) { confirming = nil }
                Button("Clear local protection",role:.destructive) { clear(captured);confirming = nil }
            } message: { _ in Text("Only local protection is cleared. The previous poll may already exist. Creating it again could make a duplicate.") }
    }
    private func load() {
        task?.cancel();busy = true;failure = nil;review = nil
        task = Task { @MainActor in
            defer { busy = false }
            do { let value = try await model.reviewPollCreation(channelID:channelID);try Task.checkCancellation();review = value }
            catch is CancellationError { }
            catch { failure = error.localizedDescription }
        }
    }
    private func clear(_ captured:NativePollCreationReview) {
        task?.cancel();busy = true;failure = nil
        task = Task { @MainActor in
            defer { busy = false }
            do { try await model.clearReviewedPollCreation(captured);try Task.checkCancellation();dismiss() }
            catch is CancellationError { }
            catch { review = nil;failure = error.localizedDescription }
        }
    }
}
