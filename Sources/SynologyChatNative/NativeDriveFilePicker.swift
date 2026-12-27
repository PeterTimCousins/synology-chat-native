import SwiftUI

struct NativeDrivePickerNavigation {
    struct Path {
        var folders: [(id: String, name: String)] = []
        var label: ChatDriveLabel?
    }

    struct Search {
        let query: String
        let origin: Path
        let options: ChatDriveSearchOptions
        let availableFolder: ChatDriveSearchOptions.Folder?

        var title: String {
            let subject = query.isEmpty ? options.filterTitle : query
            if let folder = options.folder { return subject + " in " + folder.title }
            return "Search: " + subject
        }
    }

    var path = Path()
    private(set) var search: Search?
    var canGoBack: Bool { !path.folders.isEmpty || path.label != nil || search != nil }
    var listingQuery: String? { path.folders.isEmpty ? search?.query : nil }

    var listingOptions: ChatDriveSearchOptions { path.folders.isEmpty ? search?.options ?? .init() : .init() }

    func searchFolder(at location: ChatDriveLocation) -> ChatDriveSearchOptions.Folder? {
        if let folder = path.folders.last { return .directory(id: folder.id, name: folder.name) }
        if let search { return search.availableFolder }
        return location == .myDrive ? .myDrive : nil
    }

    mutating func startSearch(_ query: String, options: ChatDriveSearchOptions = .init(),
                              availableFolder: ChatDriveSearchOptions.Folder? = nil) {
        search = Search(query: query, origin: search?.origin ?? path, options: options, availableFolder: availableFolder)
        path = Path()
    }

    mutating func clearSearch() {
        guard let search else { return }
        path = search.origin
        self.search = nil
    }

    mutating func back() {
        if !path.folders.isEmpty { path.folders.removeLast() }
        else if search != nil { clearSearch() }
        else { path.label = nil }
    }
}

struct NativeDriveFilePicker:View {
    @ObservedObject var model:NativeChatPreviewModel
    let inThread:Bool
    @Environment(\.dismiss) private var dismiss
    @State private var location:ChatDriveLocation = .myDrive
    @State private var navigation = NativeDrivePickerNavigation()
    @State private var files:[ChatDriveFile] = []
    @State private var teams:[ChatDriveTeamFolder] = []
    @State private var labels:[ChatDriveLabel] = []
    @State private var searchText = ""
    @State private var searchCurrentFolder = false
    @State private var searchOptions = ChatDriveSearchOptions()
    @State private var choosingLabels = false
    @State private var showRangeFilters = false
    @State private var offset = 0
    @State private var hasMore = false
    @State private var review:ChatDriveReview?
    @State private var access = ChatDriveAccessDraft()
    @State private var confirmAccess = false
    @State private var savedAccess = false
    private enum Activity { case reading, writing }
    @State private var activity: Activity?
    private var busy: Bool { activity != nil }
    private var writing: Bool { activity == .writing }
    @State private var uncertain = false
    @State private var failure:String?
    @State private var task:Task<Void,Never>?
    /// Return was pressed in the search field while the list was still loading.
    @State private var searchWaits = false
    @State private var epoch = -1
    @State private var channelID:Int64 = 0
    @State private var rootID:Int64?
    var body:some View {
        VStack(alignment:.leading,spacing:14) {
            HStack {Text(review == nil ? "Choose from Synology Drive" : "Review Drive link").nativeDialogTitle();Spacer();Button("Cancel") { guard !writing else { return }; task?.cancel(); dismiss() }.keyboardShortcut(.cancelAction).disabled(writing)}
            if let review {
                Label(review.file.name,systemImage:review.file.isFolder ? "folder" : "doc").font(.nativeHeading).lineLimit(2)
                Text("Add a link to your message. You can review and send it afterward.").foregroundColor(NativeChatColors.muted)
                GroupBox("Access") {
                    VStack(alignment:.leading,spacing:8) {
                        Text("Current permissions").font(.nativeHeading)
                        Text("Creating this link does not grant conversation members access. Recipients may need to request access in Drive.").font(.nativeInterface).foregroundColor(NativeChatColors.muted)
                        if review.file.shared_with.isEmpty {Text("No explicit sharing entries reported.").font(.nativeDetail)}
                        ScrollView {VStack(alignment:.leading,spacing:6) {ForEach(Array(review.file.shared_with.enumerated()),id:\.offset) {_,entry in
                            Text(permissionDescription(entry)).font(.nativeDetail).textSelection(.enabled)
                        }}}.frame(maxHeight:80)
                        Picker("Link access",selection:$access.scope) {ForEach(scopes(review)) {Text($0.title).tag($0)}}.disabled(busy || uncertain).onChange(of:access.scope) {_ in access.role = .viewer}
                        if access.scope != .keep {
                            Picker("Permission",selection:$access.role) {ForEach(review.file.roles(for:access.scope)) {Text($0.title).tag($0)}}.disabled(busy || uncertain)
                            Text(accessDescription(review)).font(.nativeDetail).foregroundColor(access.scope == .publicLink ? NativeChatColors.warning : NativeChatColors.muted).fixedSize(horizontal:false,vertical:true)
                            Button("Review access change…") {confirmAccess = true}.disabled(busy || uncertain)
                        }
                        if savedAccess && access.scope == .keep {Text("Access change confirmed by the server.").font(.nativeDetail).foregroundColor(NativeChatColors.success)}
                        if !review.file.capabilities.can_organize {Text("You can share the existing link, but cannot change this item's permissions.").font(.nativeDetail).foregroundColor(NativeChatColors.muted)}
                        if review.policy.sharing_permission?.public_sharing == true && !review.policy.allowsPublicWithoutAdvancedSetup {Text("Public links require advanced security settings. Configure these in Synology Drive.").font(.nativeDetail).foregroundColor(NativeChatColors.muted)}
                    }.frame(maxWidth:.infinity,alignment:.leading).padding(6)
                }
                Spacer()
                if let failure {Text(failure).foregroundColor(NativeChatColors.warning).fixedSize(horizontal:false,vertical:true)}
                if busy {ProgressView("Preparing Drive link…")}
                HStack {Button(uncertain ? "Refresh file" : "Back") {if uncertain {refresh(review)} else {self.review = nil;load()}}.disabled(busy);Spacer();Button("Create link and add to message") {insert(review)}.disabled(busy || uncertain || access.scope != .keep || !model.canChooseDriveFiles(inThread:inThread))}
            } else {
                Picker("Location",selection:$location) {ForEach(ChatDriveLocation.allCases) {Text($0.title).tag($0)}}.disabled(busy).onChange(of:location) {_ in navigation = NativeDrivePickerNavigation();resetSearchFields();load()}
                HStack {Button("Back") {navigation.back();restoreSearchFields();load()}.disabled(busy || !navigation.canGoBack);Text(navigation.path.folders.last?.name ?? navigation.search?.title ?? navigation.path.label?.name ?? location.title).font(.nativeHeading).lineLimit(1);Spacer();Button("Refresh") {load()}.disabled(busy)}
                HStack {
                    TextField("Search Drive",text:$searchText).onSubmit {search()}.disabled(writing)
                    Button("Search") {search()}.disabled(busy || !searchOptions.canSearch(for: searchText))
                    if navigation.search != nil {Button("Clear") {navigation.clearSearch();resetSearchFields();load()}.disabled(busy)}
                }
                HStack(spacing: 16) {
                    if let folder = navigation.searchFolder(at: location) {
                        Picker("Search in", selection: $searchCurrentFolder) {
                            Text("All Drive locations").tag(false)
                            Text(verbatim: folder.title).tag(true)
                        }
                        .frame(maxWidth: 330)
                    }
                    Toggle("Include file contents", isOn: $searchOptions.includeContents)
                    Spacer()
                    Button {
                        choosingLabels = true
                    } label: {
                        HStack(spacing: 4) {
                            Text("Labels…")
                            if !searchOptions.labels.isEmpty { Text(verbatim: "(\(searchOptions.labels.count))") }
                        }
                    }
                    .help(searchOptions.labels.map(\.name).joined(separator: ", "))
                    .sheet(isPresented: $choosingLabels) {
                        NativeDriveLabelFilter(selected: searchOptions.labels, load: { scope, offset in
                            try await model.loadDriveLabels(scope: scope, offset: offset, channelID: channelID, rootID: rootID, epoch: epoch)
                        }, apply: { searchOptions.labels = $0 })
                    }
                }
                .disabled(busy)
                HStack(spacing: 16) {
                    Picker("File type", selection: $searchOptions.fileType) {
                        ForEach(ChatDriveSearchOptions.FileType.allCases, id: \.self) { type in
                            Text(type.title).tag(type)
                        }
                    }
                    .frame(maxWidth: 330)
                    if searchOptions.fileType == .custom {
                        TextField("Extension", text: $searchOptions.extensionText)
                            .onSubmit { search() }
                    }
                    Spacer()
                }
                .disabled(busy)
                HStack(spacing: 16) {
                    Picker("Owner", selection: $searchOptions.owner) {
                        ForEach(ChatDriveSearchOptions.Owner.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    if searchOptions.owner == .named {
                        NativeDriveOwnerField(name: $searchOptions.ownerName, lookup: { query in
                            try await model.loadDriveOwners(matching: query, channelID: channelID, rootID: rootID, epoch: epoch)
                        }, submit: search)
                    }
                    Spacer()
                }
                .disabled(busy)
                DisclosureGroup("Size and date", isExpanded: $showRangeFilters) {
                    rangeFilters
                }
                .disabled(busy)
                if let issue = searchOptions.rangeIssue {
                    Text(verbatim: issue).font(.nativeDetail).foregroundColor(NativeChatColors.warning)
                }
                ScrollView {
                    LazyVStack(spacing:6) {
                        ForEach(labels) {item in Button {navigation.path.label = item;navigation.path.folders = [];load()} label:{row(item.name,detail:"Open label",symbol:"tag")}.buttonStyle(.plain).disabled(busy)}
                        ForEach(teams) { team in
                            HStack {
                                Button {
                                    navigation.path.folders.append((team.id, team.name))
                                    load()
                                } label: { row(team.name, detail: "Open team folder", symbol: "externaldrive") }
                                .buttonStyle(.plain)
                                Button("Choose folder") { select(.teamFolder(team)) }
                            }.disabled(busy || !team.capabilities.can_read)
                        }
                        ForEach(files) {file in HStack {
                            if file.isFolder {Button {navigation.path.folders.append((file.id,file.name));load()} label:{row(file.name,detail:"Open folder",symbol:"folder")}.buttonStyle(.plain).disabled(busy || !file.selectable);Button("Choose folder") {select(.file(file))}.disabled(busy || !file.selectable)}
                            else {Button {select(.file(file))} label:{row(file.name,detail:file.selectable ? ByteCountFormatter.string(fromByteCount:file.size,countStyle:.file) : "Unavailable for link sharing",symbol:"doc")}.buttonStyle(.plain).disabled(busy || !file.selectable)}
                        }}
                        if !busy && files.isEmpty && teams.isEmpty && labels.isEmpty && failure == nil {Text("No items here").foregroundColor(NativeChatColors.muted).padding(30)}
                        if hasMore {Button("Load more") {load(more:true)}.disabled(busy)}
                        if busy {ProgressView("Loading Drive…").padding(24)}
                    }
                }.frame(maxHeight:.infinity)
                if let failure {Text(failure).foregroundColor(NativeChatColors.warning).fixedSize(horizontal:false,vertical:true)}
                Text("Files stay in Drive. Review access before adding a link.").font(.nativeDetail).foregroundColor(NativeChatColors.muted)
            }
        }.padding(20).frame(width:680,height:review == nil && !showRangeFilters ? 530 : 650).foregroundColor(NativeChatColors.text).background(NativeChatColors.canvas).nativeChatAppearance().tint(NativeChatColors.accent)
            .interactiveDismissDisabled(writing)
            .confirmationDialog("Change access to this Drive item?",isPresented:$confirmAccess,titleVisibility:.visible) {
                Button("Apply access change") {changeAccess()}
                Button("Cancel",role:.cancel) {}
            } message: {Text((review?.file.name ?? "Drive item")+"\n"+(review.map(accessDescription) ?? ""))}
            .onAppear {epoch = model.accountGeneration;channelID = model.selection ?? 0;rootID = inThread ? model.threadRoot?.id : nil;model.conversationLibraryVisible = true;load()}
            .onDisappear {task?.cancel();model.conversationLibraryVisible = false}
            .onChange(of:model.accountGeneration) {if $0 != epoch {dismiss()}}.onChange(of:model.connected) {if !$0 {dismiss()}}
            .onChange(of:model.selection) {if $0 != channelID {dismiss()}}.onChange(of:model.threadRoot?.id) {if inThread && $0 != rootID {dismiss()}}
    }
    private var rangeFilters: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Picker("File size", selection: $searchOptions.sizeComparison) {
                    ForEach(ChatDriveSearchOptions.SizeComparison.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                if searchOptions.sizeComparison != .any {
                    TextField("Size in MB", text: $searchOptions.sizeMB).onSubmit { search() }
                        .frame(maxWidth: 125)
                    Text("MB")
                }
                Spacer()
            }
            HStack {
                Picker("Date", selection: $searchOptions.dateField) {
                    ForEach(ChatDriveSearchOptions.DateField.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .onChange(of: searchOptions.dateField) { field in
                    if field != .any, searchOptions.from == nil, searchOptions.through == nil {
                        searchOptions.from = Date()
                    }
                }
                Spacer()
            }
            if searchOptions.dateField != .any {
                HStack(spacing: 16) {
                    dateBound("From", date: $searchOptions.from)
                    dateBound("Through", date: $searchOptions.through)
                }
            }
        }
        .padding(.top, 5)
    }

    private func dateBound(_ label: LocalizedStringKey, date: Binding<Date?>) -> some View {
        HStack(spacing: 5) {
            Toggle(label, isOn: Binding(get: { date.wrappedValue != nil }, set: { date.wrappedValue = $0 ? Date() : nil }))
            if date.wrappedValue != nil {
                DatePicker(label, selection: Binding(get: { date.wrappedValue ?? Date() }, set: { date.wrappedValue = $0 }),
                           displayedComponents: .date)
                    .labelsHidden()
            }
        }
    }

    private func permissionDescription(_ entry:ChatJSON)->String {
        let type = entry["type"]?.string ?? "Unknown access",name = entry["display_name"]?.string ?? entry["name"]?.string ?? type,role = entry["role"]?.string ?? "Unknown role"
        return name+" · "+role
    }
    private func row(_ name:String,detail:String,symbol:String)->some View {HStack(spacing:12) {Image(systemName:symbol).frame(width:24).foregroundColor(NativeChatColors.muted);VStack(alignment:.leading,spacing:3) {Text(name).lineLimit(1).truncationMode(.middle);Text(detail).font(.nativeDetail).foregroundColor(NativeChatColors.muted)};Spacer()}.padding(10).contentShape(Rectangle())}
    private func load(more:Bool = false) {
        guard !busy else {return};activity = .reading;failure = nil;searchWaits = false;let next = more ? offset : 0
        if !more {files = [];teams = [];labels = [];offset = 0;hasMore = false}
        task = Task { @MainActor in
            defer {
                activity = nil
                if searchWaits, !Task.isCancelled {search()}
            }
            do {
                let page = try await model.loadDriveFiles(location:location,folderID:navigation.path.folders.last?.id,offset:next,channelID:channelID,rootID:rootID,epoch:epoch,labelID:navigation.path.folders.isEmpty ? navigation.path.label?.id : nil,query:navigation.listingQuery,searchOptions:navigation.listingOptions);try Task.checkCancellation()
                guard !more || !(page.files.isEmpty && page.teams.isEmpty && page.labels.isEmpty && page.hasMore),!page.files.contains(where:{new in files.contains(where:{$0.id == new.id})}),!page.teams.contains(where:{new in teams.contains(where:{$0.id == new.id})}),!page.labels.contains(where:{new in labels.contains(where:{$0.id == new.id})}) else {throw ChatTransferError(interfaceKey:"Drive changed while loading. Refresh before continuing.")}
                files += page.files;teams += page.teams;labels += page.labels;offset = next+page.files.count+page.teams.count+page.labels.count;hasMore = page.hasMore
            } catch is CancellationError {} catch {failure = error.localizedDescription}
        }
    }
    private func search() {
        guard !busy else {searchWaits = activity == .reading;return};let value = searchText.trimmingCharacters(in:.whitespacesAndNewlines)
        guard searchOptions.canSearch(for: searchText) else {return}
        let folder = navigation.searchFolder(at: location)
        var options = searchOptions
        options.folder = searchCurrentFolder ? folder : nil
        if options.fileType != .custom { options.extensionText = "" }
        navigation.startSearch(value, options: options, availableFolder: folder)
        load()
    }
    private func resetSearchFields() {
        searchText = ""
        searchCurrentFolder = false
        searchOptions = .init()
    }

    private func restoreSearchFields() {
        searchText = navigation.search?.query ?? ""
        searchCurrentFolder = navigation.search?.options.folder != nil
        searchOptions = navigation.search?.options ?? .init()
    }

    private func select(_ selection:ChatDriveSelection) {
        activity = .reading;failure = nil
        task = Task { @MainActor in defer {activity = nil};do {let result = try await model.reviewDriveSelection(selection,channelID:channelID,rootID:rootID,epoch:epoch);try Task.checkCancellation();review = result;access = .init();savedAccess = false} catch is CancellationError {} catch {failure = error.localizedDescription} }
    }
    private func scopes(_ review:ChatDriveReview)->[ChatDriveAccessScope] {
        ChatDriveAccessScope.allCases.filter {$0 == .keep || review.file.permissionEdits(.init(scope:$0,role:.viewer),recipients:review.recipients,policy:review.policy) != nil}
    }
    private func accessDescription(_ review:ChatDriveReview)->String {
        let role = access.role.title.lowercased()
        switch access.scope {
        case .keep:return "Keep the current permissions."
        case .members:return "Give "+review.recipients.map(\.name).joined(separator:", ")+" permission to "+role+". Guests and bots are excluded. Existing roles for these people will be replaced; other access stays as shown above."
        case .internalLink:return "People on this NAS who have the link will be able to "+role+". This replaces any public link policy; individual permissions stay as shown above."
        case .publicLink:return "Anyone with this link will be able to "+role+" without signing in. This replaces any internal link policy; individual permissions stay as shown above."
        }
    }
    private func changeAccess() {
        guard let review else {return};activity = .writing;failure = nil;let proposed = access
        task = Task { @MainActor in
            defer {activity = nil}
            do {self.review = try await model.changeDriveAccess(review,draft:proposed);access = .init();savedAccess = true}
            catch let changed as ChatDriveAccessFailure where changed.uncertain || changed.stale {uncertain = true;failure = changed.message+(changed.stale ? "" : " Refresh to inspect current access before another change.")}
            catch is CancellationError {}
            catch {failure = error.localizedDescription}
        }
    }
    /// Reads the same file again. The chosen access stays, so that it can be reviewed again.
    private func refresh(_ review:ChatDriveReview) {
        activity = .reading;failure = nil
        task = Task { @MainActor in
            defer {activity = nil}
            do {
                let value = try await model.refreshDriveReview(review);try Task.checkCancellation()
                self.review = value;uncertain = false
                if !scopes(value).contains(access.scope) {access = .init()}
            } catch is CancellationError {}
            catch {failure = error.localizedDescription}
        }
    }
    private func insert(_ review:ChatDriveReview) {
        activity = .writing;failure = nil
        task = Task { @MainActor in
            defer {activity = nil}
            do {try await model.insertDriveLink(review);dismiss()}
            catch is CancellationError {uncertain = true;failure = "Link preparation was interrupted. Refresh the file before trying again; no chat message was sent."}
            catch {uncertain = true;failure = error.localizedDescription+" No chat message was sent. Refresh the file before trying again."}
        }
    }
}

private struct NativeDriveLabelFilter: View {
    @Environment(\.dismiss) private var dismiss
    @State private var selection: [ChatDriveLabel]
    @State private var scope = ChatDriveLabel.Scope.personal
    let load: (ChatDriveLabel.Scope, Int) async throws -> ChatDriveBrowsePage
    let apply: ([ChatDriveLabel]) -> Void

    init(selected: [ChatDriveLabel], load: @escaping (ChatDriveLabel.Scope, Int) async throws -> ChatDriveBrowsePage,
         apply: @escaping ([ChatDriveLabel]) -> Void) {
        _selection = State(initialValue: selected)
        self.load = load
        self.apply = apply
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Filter by labels").nativeDialogTitle()
            Picker("Label group", selection: $scope) {
                ForEach(ChatDriveLabel.Scope.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            NativeDriveLabelChoices(selection: $selection) { offset in try await load(scope, offset) }
                .id(scope)
            HStack {
                Button("Clear selection") { selection = [] }.disabled(selection.isEmpty)
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Apply") { apply(selection); dismiss() }.buttonStyle(NativeSendButtonStyle()).keyboardShortcut(.defaultAction)
            }
        }
        .padding(20).frame(width: 410, height: 350)
        .foregroundColor(NativeChatColors.text).background(NativeChatColors.canvas).nativeChatAppearance()
    }
}

private struct NativeDriveLabelChoices: View {
    @Binding var selection: [ChatDriveLabel]
    let load: (Int) async throws -> ChatDriveBrowsePage
    @State private var labels: [ChatDriveLabel] = []
    @State private var loading = true
    @State private var hasMore = false
    @State private var errorMessage: String?
    @State private var request = 0

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 10) {
                ForEach(labels) { label in
                    Toggle(isOn: Binding(get: { selection.contains { $0.id == label.id } }, set: { enabled in
                        selection.removeAll { $0.id == label.id }
                        if enabled { selection.append(label) }
                    })) { Text(verbatim: label.name) }
                }
                if loading { ProgressView("Loading labels…") }
                else if let errorMessage {
                    Text(verbatim: errorMessage).foregroundColor(NativeChatColors.warning)
                    Button("Try again") { labels = []; loading = true; request += 1 }
                } else if hasMore {
                    Button("Load more") { loading = true; request += 1 }
                } else if labels.isEmpty {
                    Text("No labels").foregroundColor(NativeChatColors.muted)
                }
            }
            .padding(4).frame(maxWidth: .infinity, alignment: .leading)
        }
        .task(id: request) {
            do {
                let page = try await load(labels.count)
                try Task.checkCancellation()
                let existing = Set(labels.map(\.id))
                guard page.labels.allSatisfy({ !existing.contains($0.id) }) else {
                    throw ChatTransferError(interfaceKey: "Drive changed while loading. Refresh before continuing.")
                }
                labels += page.labels
                hasMore = page.hasMore
                errorMessage = nil
            } catch {
                guard !Task.isCancelled else { return }
                errorMessage = error.localizedDescription
            }
            loading = false
        }
    }
}

private struct NativeDriveOwnerField: View {
    @Binding var name: String
    let lookup: (String) async throws -> [ChatDriveOwner]
    let submit: () -> Void

    @State private var matches: [ChatDriveOwner] = []
    @State private var completedQuery: String?
    @State private var unavailable = false

    var body: some View {
        let term = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let current = completedQuery == term
        HStack(spacing: 8) {
            TextField("Drive username", text: $name).onSubmit(submit)
            if !term.isEmpty {
                Picker("Matching users", selection: Binding<String?>(get: { nil }, set: { choice in
                    if let choice { name = choice }
                })) {
                    Text(current && unavailable ? "Lookup unavailable" : current && matches.isEmpty ? "No matching users" : "Matching users")
                        .tag(nil as String?)
                    if current {
                        ForEach(matches) { owner in
                            Text(verbatim: owner.title).tag(Optional(owner.name))
                        }
                    }
                }
                .labelsHidden()
                .disabled(!current || matches.isEmpty)
            }
        }
        .task(id: term) {
            guard ChatDriveOwner.validName(term) else {
                matches = []; completedQuery = nil
                return
            }
            do {
                try await Task.sleep(nanoseconds: 250_000_000)
                let result = try await lookup(term)
                try Task.checkCancellation()
                matches = result
                unavailable = false
            } catch {
                guard !Task.isCancelled else { return }
                matches = []
                unavailable = true
            }
            completedQuery = term
        }
    }
}
