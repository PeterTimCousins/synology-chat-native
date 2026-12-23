import SwiftUI

struct NativePostHashtagsView: View {
    @ObservedObject var model: NativeChatPreviewModel
    let post: ChatPost
    @Environment(\.dismiss) private var dismiss
    @State private var snapshot: ChatPostHashtagSnapshot?
    @State private var tag = ""
    @State private var busy = false
    @State private var failure: String?
    @State private var task: Task<Void, Never>?
    @State private var revision = UUID()
    @State private var epoch = -1
    @State private var channelTags: [String] = []
    @State private var fieldFocused = true
    @State private var highlighted: Int?
    /// Tags already used in this conversation that match what has been typed and are not on the message yet.
    static func suggestions(for query: String, from tags: [String], excluding used: Set<String>) -> [String] {
        guard !query.isEmpty else { return [] }
        return Array(ChatSearchMatch.ranked(tags.filter { ChatHashtags.valid($0) && !used.contains($0) && $0 != query }, query: query).prefix(5))
    }
    private func suggestions(_ snapshot: ChatPostHashtagSnapshot) -> [String] {
        Self.suggestions(for: tag, from: channelTags, excluding: Set(snapshot.indexed).union(snapshot.additional.map(\.hashtag)))
    }
    private func canAdd(_ value: String, to snapshot: ChatPostHashtagSnapshot) -> Bool {
        allowed && ChatHashtags.valid(value) && !snapshot.indexed.contains(value) && !snapshot.additional.contains { $0.hashtag == value }
    }
    private func add(_ value: String) {
        guard let snapshot, canAdd(value, to: snapshot) else { return }
        change(value, enabled: true)
    }
    private func handle(_ command: NativeEmojiPickerNavigation.Command, suggestions: [String]) -> Bool {
        switch command {
        case .up, .down:
            guard !suggestions.isEmpty else { return false }
            // Up from the first suggestion returns to the text as typed.
            highlighted = command == .up && (highlighted ?? 0) == 0 ? nil : NativeEmojiPickerNavigation.move(selected: highlighted, count: suggestions.count, columns: 1, command: command)
            // The keyboard stays in the field, so VoiceOver has to be told which suggestion Return would add.
            if let highlighted {
                NSAccessibility.post(element: NSApp.mainWindow ?? NSApp as Any, notification: .announcementRequested,
                                     userInfo: [.announcement: "#" + suggestions[highlighted], .priority: NSAccessibilityPriorityLevel.high.rawValue])
            }
            return true
        case .submit:
            add(highlighted.flatMap { suggestions.indices.contains($0) ? suggestions[$0] : nil } ?? tag)
            return true
        default: return false
        }
    }
    private var allowed: Bool { !busy && model.canChangePostHashtags(post) }
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("Message hashtags").nativeDialogTitle(); Spacer()
                NativeRefreshButton { load() }.disabled(busy || model.pendingMessageActions.contains(post.id))
                NativeCloseButton { dismiss() }.keyboardShortcut(.cancelAction).disabled(busy)
            }
            Text("Added tags organize this message without changing its text.").font(.nativeInterface).foregroundColor(NativeChatColors.muted)
            if let snapshot {
                let matches = suggestions(snapshot)
                if !snapshot.otherIndexed.isEmpty {
                    Text("Other indexed tags: " + snapshot.otherIndexed.map { "#" + $0 }.joined(separator: " "))
                        .font(.nativeDetail).foregroundColor(NativeChatColors.muted)
                }
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        if snapshot.additional.isEmpty { Text("No added hashtags.").foregroundColor(NativeChatColors.muted) }
                        ForEach(snapshot.additional) { item in
                            HStack {
                                Text("#" + item.hashtag).foregroundColor(NativeChatColors.accent)
                                Spacer()
                                Text("Added by " + (item.user_id.flatMap { model.names[$0] } ?? "Unknown user")).font(.nativeDetail).foregroundColor(NativeChatColors.muted)
                                Button("Remove") { change(item.hashtag, enabled: false) }
                                    .accessibilityLabel("Remove added hashtag " + item.hashtag)
                                    .disabled(!allowed || !ChatHashtags.valid(item.hashtag))
                            }.padding(10).background(NativeChatColors.surface).clipShape(RoundedRectangle(cornerRadius: 7))
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
                HStack {
                    NativeEmojiPickerSearchField(text: $tag, focused: $fieldFocused, label: NativeLocalizedStrings.text("New added hashtag"),
                                                 placeholder: NativeLocalizedStrings.text("Hashtag without #"), isSearch: false) { handle($0, suggestions: matches) }
                    Button("Add") { add(tag) }.disabled(!canAdd(tag, to: snapshot))
                }
                if !matches.isEmpty {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(matches.enumerated()), id: \.element) { index, name in
                            Button { add(name) } label: {
                                Text(verbatim: "#" + name).frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 10).padding(.vertical, 5)
                                    .background(highlighted == index ? NativeChatColors.selected : Color.clear).contentShape(Rectangle())
                            }.buttonStyle(.plain).disabled(!allowed).accessibilityLabel("Add hashtag " + name)
                                .accessibilityAddTraits(highlighted == index ? .isSelected : [])
                        }
                    }.background(NativeChatColors.surface).clipShape(RoundedRectangle(cornerRadius: 7))
                        .accessibilityElement(children: .contain).accessibilityLabel("Hashtag suggestions")
                }
                Text("\(tag.utf16.count)/32 · No spaces or punctuation such as #, / or .").font(.nativeDetail).foregroundColor(NativeChatColors.muted)
            }
            if busy { ProgressView("Updating message tags…") }
            if let failure { Text(failure).font(.nativeInterface).foregroundColor(NativeChatColors.warning) }
            if model.postHashtagsNeedRefresh.contains(post.id) { Text("The previous change could not be confirmed. Refresh to check the server before changing tags again.").font(.nativeInterface).foregroundColor(NativeChatColors.warning) }
        }.padding(20).frame(width: 560, height: 480).background(NativeChatColors.canvas).foregroundColor(NativeChatColors.text).nativeChatAppearance()
            .onAppear { epoch = model.accountGeneration; load() }
            // Suggestions are a convenience: the field works without them.
            .task(id: model.accountGeneration) { channelTags = (try? await model.channelHashtags(channelID: post.channel_id)) ?? [] }
            .onChange(of: tag) { _ in highlighted = nil }
            .onChange(of: model.accountGeneration) { _ in task?.cancel(); snapshot = nil; dismiss() }
            .onChange(of: model.canViewPostHashtags(post)) { allowed in if !allowed { task?.cancel(); snapshot = nil; dismiss() } }
            .onDisappear { revision = UUID(); task?.cancel(); snapshot = nil }
    }
    private func load() {
        guard !busy, epoch == model.accountGeneration else { return }
        busy = true; failure = nil; let key = UUID(); revision = key
        task = Task {
            do { let value = try await model.postHashtags(post); guard !Task.isCancelled, revision == key else { return }; snapshot = value }
            catch { guard !Task.isCancelled, revision == key else { return }; failure = "Could not load tags. Try Refresh when connected." }
            if revision == key { busy = false; task = nil }
        }
    }
    private func change(_ value: String, enabled: Bool) {
        guard allowed, let snapshot, epoch == model.accountGeneration else { return }
        busy = true; failure = nil; let key = UUID(), typed = tag; revision = key
        task = Task {
            do {
                let updated = try await model.changeAdditionalHashtag(snapshot, hashtag: value, enabled: enabled)
                guard !Task.isCancelled, revision == key else { return }
                self.snapshot = updated
                if enabled {
                    // Keep anything typed for the next tag while this one was being added.
                    if tag == typed { tag = "" }
                    if !channelTags.contains(value) { channelTags.append(value) }
                    fieldFocused = true
                }
            } catch {
                guard !Task.isCancelled, revision == key else { return }
                failure = (error as? ChatTransferError)?.errorDescription ?? NativeLocalizedStrings.text("Could not update this tag. Refresh to check its current state.")
            }
            if revision == key { busy = false; task = nil }
        }
    }
}
