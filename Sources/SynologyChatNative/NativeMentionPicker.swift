import SwiftUI

struct NativeMentionPicker: View {
    @ObservedObject var model: NativeChatPreviewModel
    let channelID: Int64
    var rootID: Int64? = nil
    var restoreFocus: () -> Void = {}
    let choose: (String) -> Void
    @State private var loadedScope: NativeChatPreviewModel.MentionScope?
    private var scope: NativeChatPreviewModel.MentionScope? { model.mentionScope(channelID: channelID, rootID: rootID) }
    @State private var query = ""
    @State private var choices: [ChatMentionChoice] = []
    @State private var loading = true
    @State private var searchFocused = true
    @State private var selectedID: String?
    @Environment(\.dismiss) private var dismiss
    @State private var error: String?
    private var matches: [ChatMentionChoice] { loadedScope == scope ? ChatMentionChoice.matches(choices, query: query) : [] }
    var body: some View {
        let matches = self.matches
        VStack(alignment: .leading, spacing: 12) {
            Text("Mention someone").font(.nativeHeading)
            NativeEmojiPickerSearchField(text: Binding(get: { query }, set: {
                if query != $0 { selectedID = nil; query = $0 }
            }), focused: $searchFocused, label: "Find someone to mention", placeholder: "Find a person", command: handleCommand)
                .frame(height: 24)
            ScrollViewReader { proxy in
                ScrollView {
                    if loading { ProgressView("Loading people…").padding() }
                    else if let error { Text(error).font(.nativeInterface); Button("Try again") { Task { await load() } } }
                    else if matches.isEmpty { Text("No matching people").foregroundColor(NativeChatColors.muted).padding() }
                    else {
                        NativeMentionRows(items: matches, outside: \.outsideConversation, background: NativeChatColors.surface) { _, choice in
                            Button {
                                insert(choice.id)
                            } label: {
                                NativeMentionChoiceRow(model: model, choice: choice)
                                    .padding(7).contentShape(Rectangle())
                                    .background(selectedID == choice.id ? NativeChatColors.accent.opacity(0.2) : Color.clear,
                                                in: RoundedRectangle(cornerRadius: 6))
                            }.buttonStyle(.plain)
                                .accessibilityLabel(model.mentionLabel(choice))
                                .accessibilityAddTraits(selectedID == choice.id ? [.isSelected] : [])
                                .id(choice.id)
                        }
                    }
                }.frame(height: loading || error != nil ? 150 : min(230, max(100, CGFloat(matches.count) * 48)))
                    .onChange(of: matches.firstIndex { $0.id == selectedID }) { index in
                        if let index { proxy.scrollTo(matches[index].id, anchor: .center) }
                    }
            }
            if !matches.isEmpty {
                Text("↑ or ↓ to choose · Return to insert").font(.nativeDetail).foregroundColor(NativeChatColors.muted)
            }
        }.padding(16).frame(width: 320).background(NativeChatColors.surface)
            .foregroundColor(NativeChatColors.text).nativeChatAppearance()
            .onAppear { searchFocused = true }.task(id: scope) { await load() }
    }
    private func handleCommand(_ command: NativeEmojiPickerNavigation.Command) -> Bool {
        switch command {
        case .cancel:
            dismiss()
            if scope != nil, model.canInteract, !model.isEditingMessage { restoreFocus() }
        case .left, .right:
            return false
        case .up, .down:
            let items = matches
            let current = items.firstIndex { $0.id == selectedID }
            if let next = NativeEmojiPickerNavigation.move(selected: current, count: items.count, columns: 1, command: command) {
                selectedID = items[next].id
                NativeAnnouncement.post(model.mentionLabel(items[next]))
            }
        case .submit:
            // A directory refresh may remove the highlighted person. Keep Return bound to that choice.
            if let id = selectedID ?? matches.first?.id { insert(id) }
        }
        return true
    }

    private func insert(_ id: String) {
        guard let scope, scope == loadedScope, model.canInteract, !model.sending, !model.isEditingMessage,
              let current = matches.first(where: { $0.id == id }) else { return }
        choose(current.text(encrypted: scope.encrypted))
    }

    private func load() async {
        loading = true; error = nil; choices = []; loadedScope = nil
        guard let initial = scope else { loading = false; return }
        do {
            let loaded = try await model.mentionChoices(channelID: channelID)
            guard !Task.isCancelled, scope == initial else { return }
            choices = loaded; loadedScope = initial
        } catch {
            guard !Task.isCancelled, scope == initial else { return }
            self.error = "Could not load people. Try again when connected."
        }
        loading = false
    }
}

/// The two groups share one index space for keyboard navigation. The heading
/// stays above directory results even when the selected account is far down.
struct NativeMentionRows<Item: Identifiable, Row: View>: View {
    let items: [Item]
    let outside: KeyPath<Item, Bool>
    let background: Color
    @ViewBuilder let row: (Int, Item) -> Row

    var body: some View {
        let boundary = items.firstIndex { $0[keyPath: outside] } ?? items.endIndex
        LazyVStack(alignment: .leading, spacing: 2, pinnedViews: [.sectionHeaders]) {
            rows(in: items[..<boundary])
            if boundary < items.endIndex {
                Section {
                    rows(in: items[boundary...])
                } header: {
                    Text("Outside this conversation").font(.system(size: 12, weight: .semibold))
                        .foregroundColor(NativeChatColors.muted)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(background)
                        .accessibilityAddTraits(.isHeader)
                }
            }
        }
    }

    private func rows(in group: ArraySlice<Item>) -> some View {
        ForEach(Array(zip(group.indices, group)), id: \.1.id) { index, item in
            row(index, item)
        }
    }
}

struct NativeMentionChoiceRow: View {
    @ObservedObject var model: NativeChatPreviewModel
    let choice: ChatMentionChoice
    var body: some View {
        let labels = choice.labels(format: model.nameFormat)
        HStack(spacing: 10) {
            switch choice {
            case .person(let person, _): NativeUserAvatar(avatars: model.avatars, user: person, name: labels.name, size: 26, presence: model.presence(person.user_id))
            case .channel, .here: Image(systemName: "person.3.fill").frame(width: 26)
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: labels.name).font(.system(size: 13, weight: .medium))
                if let detail = labels.detail { Text(verbatim: detail).font(.nativeDetail).foregroundColor(NativeChatColors.muted) }
            }
            Spacer()
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(model.mentionLabel(choice))
    }
}

struct NativeComposerEmojiPicker: View {
    @ObservedObject var preferences: ChatEmojiPreferences
    let chooseEmoji: (ChatReactionKind) -> Void
    let chooseSticker: (String) -> Void
    @ObservedObject var assets: NativeStickerAssets
    @State private var mode = 0
    var body: some View {
        VStack(spacing: 0) {
            Picker("Insert type", selection: $mode) { Text("Emoji").tag(0); Text("Stickers").tag(1) }
                .pickerStyle(.segmented).padding(.horizontal, 16).padding(.top, 12)
            if mode == 0 { NativeReactionPicker(title: "Insert emoji", preferences: preferences) { kind in
                chooseEmoji(kind)
            } }
            else { NativeStickerPicker(assets: assets, title: "Send a sticker", choose: chooseSticker) }
        }.background(NativeChatColors.surface).nativeChatAppearance()
    }
}
