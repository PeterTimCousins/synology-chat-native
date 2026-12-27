import SwiftUI

struct NativeIncompleteDestinationsNotice: View {
    var body: some View {
        Text("Some conversations could not be loaded. Refresh to try again.").font(.nativeDetail).foregroundColor(NativeChatColors.warning).fixedSize(horizontal: false, vertical: true)
    }
}

struct NativeQuickSwitcherView: View {
    @ObservedObject var model: NativeChatPreviewModel
    @Environment(\.dismiss) private var dismiss
    @State private var snapshot: ChatQuickSwitchSnapshot?
    @State private var query = ""
    @State private var scope = 0
    @State private var selected: String?
    @State private var loading = false
    @State private var opening = false
    @State private var failure: String?
    @State private var task: Task<Void, Never>?
    @State private var confirmation: ChatQuickSwitchEntry?
    @State private var epoch = -1
    /// The list the confirmation was asked for; a refresh may replace the visible one meanwhile.
    @State private var reviewed: ChatQuickSwitchSnapshot?
    /// Known destinations can be used while the server is still being asked.
    private var waiting: Bool { loading && snapshot == nil }
    private var matches: [ChatQuickSwitchEntry] { snapshot?.filtered(query: query, scope: scope, nameFormat: model.nameFormat) ?? [] }
    private var entries: [ChatQuickSwitchEntry] { Array(matches.prefix(100)) }
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("Quick switcher").nativeDialogTitle()
                Spacer()
                NativeRefreshButton { load() }.disabled(loading || opening)
                Button("Cancel") { cancel() }.keyboardShortcut(.cancelAction).disabled(opening)
            }
            NativeQuickSwitchSearch(text: Binding(get: { query }, set: { value in
                guard query != value else { return }
                query = value
                selected = entries.first?.id
                NativeAnnouncement.post(entries.first.map(label) ?? (waiting ? nil : NativeLocalizedStrings.text("No matching destinations")), afterTyping: true)
            }), enabled: !opening, move: move, submit: submit, cancel: cancel).frame(height: 32)
            Picker("Quick switch scope", selection: Binding(get: { scope }, set: { value in
                guard scope != value else { return }
                scope = value
                selected = entries.first?.id
            })) { Text("All").tag(0); Text("Channels").tag(1); Text("Conversations").tag(2) }.pickerStyle(.segmented)
            if waiting { ProgressView("Loading destinations…") }
            if snapshot?.isIncomplete == true { NativeIncompleteDestinationsNotice() }
            if let failure { Text(failure).font(.nativeInterface).foregroundColor(NativeChatColors.warning).fixedSize(horizontal: false, vertical: true) }
            if let error = model.conversationStartRecoveryError { Text(error).font(.nativeDetail).foregroundColor(NativeChatColors.warning).fixedSize(horizontal: false, vertical: true) }
            if !model.pendingConversationStarts.isEmpty, !opening { NativePendingConversationStarts(model: model) }
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 4) {
                        ForEach(entries) { entry in
                            Button { selected = entry.id; activate(entry) } label: {
                                HStack(spacing: 12) {
                                    if let person = entry.person, !entry.encrypted {
                                        NativeUserAvatar(avatars: model.avatars, user: person, name: entry.title(in: model.nameFormat), size: 24, presence: model.presence(person.user_id))
                                    } else {
                                        Image(systemName: entry.encrypted ? "lock.shield" : entry.named ? entry.channel?.channelSymbol ?? "number" : entry.channel?.type == "chatbot" ? "sparkles" : "bubble.left.and.bubble.right").frame(width: 24)
                                    }
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(entry.title(in: model.nameFormat)).font(.nativeHeading).italic(entry.isDeactivated).lineLimit(1)
                                        Text(entry.isDeactivated ? NativeLocalizedStrings.text("Deactivated user") : entry.subtitle).font(.nativeDetail).foregroundColor(NativeChatColors.muted).lineLimit(1)
                                    }
                                    Spacer()
                                    if let time = model.lastActivity(entry) { Text(verbatim: time).font(.nativeDetail).foregroundColor(NativeChatColors.muted).lineLimit(1).fixedSize() }
                                    if let channel = entry.channel, channel.badgeUnreadCount > 0 { NativeSidebarCount(count: channel.badgeUnreadCount) }
                                    if entry.id == selected { Image(systemName: "return").font(.nativeDetail) }
                                }.padding(12).frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                                    .background(entry.id == selected ? NativeChatColors.selected : Color.clear).cornerRadius(8)
                            }.buttonStyle(.plain).id(entry.id).disabled(opening || waiting)
                                .accessibilityLabel(label(entry))
                        }
                        if entries.isEmpty && !waiting { Text(query.isEmpty ? "Type a name to find a conversation or channel." : "No matching destinations").foregroundColor(NativeChatColors.muted).frame(maxWidth: .infinity).padding(.vertical, 50) }
                    }
                }.frame(height: 330)
                    .onChange(of: model.nameFormat) { _ in
                        guard let id = selected else { return }
                        if entries.contains(where: { $0.id == id }) { proxy.scrollTo(id, anchor: .center) }
                        else { selected = nil }
                    }
                    .onChange(of: selected) { _ in if let selected { proxy.scrollTo(selected, anchor: .center) } }
            }
            HStack {
                Text(matches.count > 100 ? "First 100 results · refine your search" : "↑ ↓ choose · Return opens · Esc closes").font(.nativeDetail).foregroundColor(NativeChatColors.muted)
                Spacer()
                if opening { ProgressView().controlSize(.small) }
                Button("Open") { submit() }.disabled(selected == nil || waiting || opening)
            }
        }.padding(20).frame(width: 650).foregroundColor(NativeChatColors.text).background(NativeChatColors.canvas).nativeChatAppearance().tint(NativeChatColors.accent)
            .interactiveDismissDisabled(opening)
            .onAppear { epoch = model.accountGeneration; model.conversationLibraryVisible = true; load() }
            .onDisappear { task?.cancel(); model.conversationLibraryVisible = false }
            .onChange(of: model.accountGeneration) { if $0 != epoch { dismiss() } }
            .onChange(of: model.connected) { if !$0 { dismiss() } }
            .confirmationDialog("Start a conversation with \(confirmation?.title(in: model.nameFormat) ?? "this person")?", isPresented: Binding(get: { confirmation != nil }, set: { if !$0 { confirmation = nil } }), titleVisibility: .visible) {
                Button("Start conversation") { if let entry = confirmation, let reviewed { open(entry, in: reviewed) }; confirmation = nil }
                Button("Cancel", role: .cancel) { confirmation = nil }
            } message: { Text("This creates or opens a direct conversation. No message will be sent.") }
    }
    private func label(_ entry: ChatQuickSwitchEntry) -> String {
        let presence = entry.encrypted ? nil : model.presence(entry.person?.user_id)
        return [entry.title(in: model.nameFormat), presence?.label, entry.isDeactivated ? NativeLocalizedStrings.text("Deactivated user") : entry.subtitle,
                model.lastActivity(entry).map { NativeLocalizedStrings.object("Last active: %@", $0) },
                entry.id == selected ? "selected" : nil].compactMap { $0 }.joined(separator: ", ")
    }
    private func move(_ delta: Int) { guard !waiting && !opening else { return }; selected = ChatQuickSwitchSelection.move(selected, in: entries, delta: delta); NativeAnnouncement.post(entries.first { $0.id == selected }.map(label)) }
    private func submit() { guard !waiting && !opening, let entry = entries.first(where: { $0.id == selected }) else { return }; activate(entry) }
    private func activate(_ entry: ChatQuickSwitchEntry) {
        guard let snapshot, !opening else { return }
        if entry.channel == nil {
            guard model.conversationStartRecoveryError == nil, !model.quickSwitchStartPending(entry, snapshot: snapshot) else { failure = "This conversation start needs verification. Refresh before trying again."; return }
            reviewed = snapshot; confirmation = entry
        } else { open(entry, in: snapshot) }
    }
    private func open(_ entry: ChatQuickSwitchEntry, in snapshot: ChatQuickSwitchSnapshot) {
        guard !opening else { return }; opening = true; failure = nil
        let refresh = task
        task = Task { @MainActor in
            defer { opening = false }
            // The choice is checked on its own, so the list no longer needs refreshing.
            refresh?.cancel(); await refresh?.value
            do {
                if try await model.openQuickSwitch(entry, snapshot: snapshot) { dismiss() }
                else { failure = "The active conversation changed while waiting. Refresh the switcher when ready." }
            } catch is CancellationError { }
            catch { failure = error.localizedDescription }
        }
    }
    private func cancel() { guard !opening else { return }; task?.cancel(); dismiss() }
    private func load() {
        guard !loading && !opening else { return }; loading = true; failure = nil
        if snapshot == nil { snapshot = model.quickSwitchPreview(); selected = entries.first?.id }
        task = Task { @MainActor in
            defer { loading = false }
            do {
                let refreshed = try await model.loadQuickSwitcher()
                let previous = entries.first { $0.id == selected }
                snapshot = refreshed
                if let previous {
                    // Never move a choice to a different conversation: Return would open that one.
                    let id = refreshed.current(previous)?.id
                    selected = entries.contains { $0.id == id } ? id : nil
                } else { selected = entries.first?.id }
            }
            catch is CancellationError { }
            catch { failure = error.localizedDescription }
        }
    }
}
