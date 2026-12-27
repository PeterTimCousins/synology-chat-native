import SwiftUI

struct NativeArchiveSearchView:View {
    @ObservedObject var model:NativeChatPreviewModel
    let kind:ChatArchiveKind
    let name:String
    let scopes:[ChatArchive]
    let onOpen:(ChatArchiveMatch)->Void
    var initialQuery = ""
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var fieldFocused = false
    @State private var submitted:ChatSearchQuery?
    @State private var collection:ChatArchiveCollection = .messages
    @State private var selectedPeriod:Int64 = 0
    @State private var results = ChatSearchResults<ChatArchiveMatch>()
    @State private var total:Int?
    @State private var busy = false
    @State private var failure:String?
    @State private var task:Task<Void,Never>?
    @State private var request = UUID()
    @State private var session = -1
    @State private var attachment:NativeArchiveAttachmentTarget?
    @State private var opening:ChatArchiveMatch?
    private var readable:[ChatArchive] { scopes.filter { $0.isReadable && model.canReadArchive($0) && model.archivePeriodPresentation($0).isAvailable } }
    private var chosen:[ChatArchive] { readable.filter { selectedPeriod == 0 || $0.id == selectedPeriod } }
    private var field:NativeArchiveSearchField { .init(model:model,query:$query,submit:{ search(reset:true) },cancel:{ dismiss() },focusChanged:{ fieldFocused = $0 }) }
    var body:some View {
        VStack(spacing:0) {
            HStack {
                Text("Search archived history").nativeDialogTitle()
                Spacer()
                Button { dismiss() } label:{ Image(systemName:"xmark") }.accessibilityLabel("Close archive search").keyboardShortcut(fieldFocused ? nil : .cancelAction)
            }.buttonStyle(NativeToolbarButtonStyle()).nativeDialogBar()
            field.padding(.horizontal,20).padding(.bottom,12)
            HStack {
                Picker("Archive period",selection:$selectedPeriod) {
                    Text("All periods").tag(Int64(0))
                    ForEach(readable) { Text(period($0)).tag($0.id) }
                }
                if let total { Text(NativeLocalizedStrings.count("%lld results",Int64(total))).font(.nativeDetail).foregroundColor(NativeChatColors.muted) }
            }.padding(.horizontal,20).padding(.bottom,12)
            Picker("Archived collection",selection:$collection) { ForEach(ChatArchiveCollection.allCases) { Text($0.title).tag($0) } }.pickerStyle(.segmented).padding(.horizontal,20).padding(.bottom,14)
            Divider()
            if let failure { Text(failure).foregroundColor(NativeChatColors.warning).padding(12) }
            ScrollView {
                LazyVStack(alignment:.leading,spacing:12) {
                    if results.rows.isEmpty && !busy && failure == nil && total != nil { Text("No matching archived messages").foregroundColor(NativeChatColors.muted).frame(maxWidth:.infinity).padding(.vertical,70) }
                    ForEach(results.rows) { match in
                        VStack(alignment:.leading,spacing:8) {
                            HStack {
                                NativeAuthorName(model: model, userID: match.post.displayAuthorID).font(.nativeHeading)
                                Spacer()
                                Text(model.formattedDate(match.post.date)).font(.nativeDetail).foregroundColor(NativeChatColors.muted)
                            }
                            if (match.post.delete_at ?? 0) > 0 { Text("Message deleted").italic() }
                            else if match.post.type == "system" {
                                NativeArchivedNotice(notice:match.post,archive:match.archive,model:model,loaded:results.rows.filter { $0.archive.id == match.archive.id }.map(\.post),
                                                     canOpen:!busy,searchHashtag:searchHashtag) { onOpen($0);dismiss() }
                            }
                            else {
                                NativeArchivedMessageContent(post: match.post, archive: match.archive, model: model, searchHashtag: searchHashtag)
                                if model.canOpenArchiveAttachment(match.post,archive:match.archive) {
                                    let filename = model.archiveFilename(match.post,archive:match.archive)
                                    NativeArchivedPicture(post:match.post,archive:match.archive,model:model) { attachment = .init(archive:match.archive,post:match.post) }
                                    Button { attachment = .init(archive:match.archive,post:match.post) } label: {
                                        Label { Text(verbatim:filename).lineLimit(1).truncationMode(.middle) } icon: { Image(systemName:match.post.file_props?.is_image == true ? "photo" : "doc") }
                                    }.accessibilityLabel("Open archived attachment " + filename)
                                } else if !match.post.isDeletedPoll, match.post.file_props != nil { Label(model.archiveFilename(match.post,archive:match.archive),systemImage:"doc").font(.nativeInterface) }
                            }
                            HStack {
                                Text(period(match.archive)).font(.nativeDetail).foregroundColor(NativeChatColors.muted)
                                Spacer()
                                Button(match.post.isReply ? "Open archived reply" : "Open archived message") { onOpen(match);dismiss() }.disabled(busy || !model.canReadArchive(match.archive))
                            }
                        }.textSelection(.enabled).padding(16).frame(maxWidth:.infinity,alignment:.leading).background(NativeChatColors.surface).clipShape(RoundedRectangle(cornerRadius:12))
                    }
                    if busy { ProgressView("Searching archive history…").frame(maxWidth:.infinity).padding(20) }
                    if results.position.hasMore && !busy { Button("Load more archived results") { search(reset:false) }.frame(maxWidth:.infinity) }
                }.padding(20)
            }
            Text("Encrypted message text may not appear in search results. Browse an archive period to read all its messages.").font(.nativeDetail).foregroundColor(NativeChatColors.muted).padding(12)
        }.frame(width:800,height:620).foregroundColor(NativeChatColors.text).background(NativeChatColors.canvas).nativeChatAppearance().tint(NativeChatColors.accent)
            .onAppear { session = model.accountGeneration;query = initialQuery;search(reset:true) }
            .onDisappear { task?.cancel();request = UUID() }
            .sheet(item:$attachment,onDismiss:{ if let match = opening { opening = nil;onOpen(match);dismiss() } }) { target in
                NativeArchiveAttachmentView(model:model,kind:kind,name:name,archive:target.archive,post:target.post,context:[target.post],rootID:nil,
                                            hasOlder:false,hasNewer:false,loadPage:{ _,_ in nil }) { post in
                    opening = .init(archive:target.archive,post:post);attachment = nil
                }
            }
            .onChange(of:model.archiveContentEpoch) { _ in
                if scopes.contains(where:{ $0.props.channel.encrypted }) {
                    attachment = nil;opening = nil;task?.cancel();request = UUID();results = ChatSearchResults();total = nil;query = "";submitted = nil;busy = false;dismiss()
                }
            }
            // An explanation of a filter that was not accepted no longer applies once the text changes.
            .onChange(of:query) { _ in failure = nil }
            .onChange(of:collection) { _ in search(reset:true) }
            .onChange(of:selectedPeriod) { _ in search(reset:true) }
            .onChange(of:model.connected) { if !$0 { dismiss() } }
            .onChange(of:model.accountGeneration) { if $0 != session { dismiss() } }
    }
    private func searchHashtag(_ tag:String) { query = "#" + tag;search(reset:true) }
    private func period(_ item:ChatArchive)->String {
        model.archivePeriodPresentation(item).label
    }
    private func search(reset:Bool) {
        task?.cancel();request = UUID();let id = request
        if reset {
            results = ChatSearchResults();total = nil;submitted = nil
            do { submitted = try ChatSearchQuery.archive(query,users:field.users) }
            catch { busy = false;failure = error.localizedDescription;return }
        }
        let start = results.position.offset,category = collection,periods = chosen,epoch = periods.map(model.archiveContentEpoch(of:))
        guard !periods.isEmpty,let submitted else { busy = false;failure = "Choose a readable archive period and a search of up to 1,000 characters.";return }
        busy = true;failure = nil
        task = Task { @MainActor in
            defer { if request == id { busy = false } }
            do {
                let result = try await model.searchArchivedMessages(kind:kind,name:name,scopes:periods,query:submitted.keyword,collection:category,filters:submitted.filters,offset:start)
                try Task.checkCancellation();guard request == id,periods.map(model.archiveContentEpoch(of:)) == epoch else { return }
                results.append(result.matches, endingAt:result.position)
                total = result.total
            } catch is CancellationError { }
            catch let error as ChatTransferError { if request == id { failure = error.localizedDescription } }
            catch { if request == id { failure = "Could not search archive history. Refresh the archive and try again." } }
        }
    }
}
