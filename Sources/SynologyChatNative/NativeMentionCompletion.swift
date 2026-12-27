import SwiftUI
import AppKit

/// Shared by message and reply composers and their inline editors. Catalogue requests are scoped to an
/// active trigger and cancelled when its account/channel/thread context changes.
struct NativeAutocompleteComposer: View {
    @ObservedObject var model: NativeChatPreviewModel
    let channelID: Int64
    var rootID: Int64? = nil
    struct EditSession {
        let owner: UUID
        let session: UUID?
        let cancel: () -> Void
    }
    var edit: EditSession? = nil
    @Binding var text: String
    @Binding var selection: NSRange
    var focused: Binding<Bool>
    let label: String
    var help = NativeComposerText.attachmentHelp
    var minimumHeight: CGFloat = 64
    var maximumHeight: CGFloat = 64
    var automaticallySizes = false
    /// The height of a field that is shown again, until it is measured.
    var initialHeight: CGFloat? = nil
    /// The message box starts as one line.
    static let messageMinimum: CGFloat = 29
    /// About 40% of the window, leaving room for the header, the buttons and a suggestion list in a small one.
    static func maximumHeight(inWindowOf height: CGFloat, minimum: CGFloat) -> CGFloat {
        max(minimum, min(height * 0.4, height - 450).rounded(.down))
    }
    var isScheduledMessage = false
    /// A caption or description in a dialog: no commands, and Return never submits.
    var isCaption = false
    /// A poll question carries "@username", like the official client, instead of a mention token.
    var insertsPlainNames = false
    var onCancel: (() -> Void)? = nil
    /// Sends or saves the text when Return is set to do so on this Mac.
    var onSubmit: (() -> Void)? = nil
    /// The text is one line, so Return never adds another.
    var returnAlwaysSubmits = false
    var editorTarget: NativeComposerText.EditorTarget?
    var paging: NativeTimelinePaging? = nil
    var onAttachmentInput: ((NativeComposerAttachmentInput) -> Void)? = nil
    @Environment(\.isEnabled) private var enabled
    private enum Kind: Hashable {
        case member, hashtag, emoji, command
        var needsCatalogueRead: Bool { self == .member || self == .hashtag }
        var title: String {
            switch self {
            case .member: return "Mention someone"
            case .hashtag: return "Choose a hashtag"
            case .emoji: return "Choose an emoji"
            case .command: return "Commands"
            }
        }
        var accessibilityLabel: String {
            switch self {
            case .member: return "Mention suggestions"
            case .hashtag: return "Hashtag suggestions"
            case .emoji: return "Emoji suggestions"
            case .command: return "Command suggestions"
            }
        }
    }
    private struct Trigger: Equatable { let kind: Kind; let token: ChatMentionCompletion.Trigger }
    private enum Suggestion: Identifiable {
        case member(ChatMentionChoice), hashtag(String), emoji(ChatReactionKind), command(ChatSlashCommand.Suggestion)
        var hasMoreCommands: Bool {
            if case .command(let match) = self { return match.hasMoreInGroup }
            return false
        }
        var outsideConversation: Bool {
            if case .member(let person) = self { return person.outsideConversation }
            return false
        }
        var id: String {
            switch self {
            case .member(let choice): return choice.id
            case .hashtag(let tag): return "t:" + tag
            case .emoji(let kind): return ":" + kind.rawValue
            case .command(let match): return "/" + match.command.name
            }
        }
    }
    @AppStorage(NativeDesktopPreferences.returnSendsKey) private var returnSends = NativeDesktopPreferences.returnSendsByDefault
    @State private var editingSnippet: ChatPost?
    @State private var members: [ChatMentionChoice] = []
    @State private var hashtags: [String] = []
    @State private var loading = false
    @State private var failure: String?
    @State private var selectedID: String?
    @State private var dismissed: Trigger?
    /// The token for which the person moved in the list, so that Return chooses instead of sending.
    @State private var browsed: Trigger?
    @State private var retry = 0
    @State private var loadedContext: Context?
    @State private var measuredHeight:CGFloat?
    /// An inline editor learns the size of its window only after it is on screen.
    @State private var windowMaximum: CGFloat?
    @State private var emojiListHeight: CGFloat = 140
    private struct Context: Hashable { let scope: NativeChatPreviewModel.MentionScope; let kind: Kind; let retry: Int; let editSession: UUID? }
    private var returnSubmits: Bool { (returnSends || returnAlwaysSubmits) && !isScheduledMessage && onSubmit != nil }
    /// In a dialog or an inline editor the buttons beside the text have to be reachable.
    private var tabMovesFocus: Bool { isCaption || isScheduledMessage || edit != nil }
    private var canComplete: Bool {
        guard enabled, focused.wrappedValue, model.connected, model.selection == channelID, model.selectedChannel?.is_joined != false, model.canRead(channelID),
              rootID == nil || model.threadRoot?.id == rootID else { return false }
        if let edit {
            return edit.session != nil && model.messageEditorSession(owner: edit.owner) == edit.session && !model.isSavingMessageEdit
        }
        return isScheduledMessage ? model.canManageSchedules(channelID: channelID) : !model.isEditingMessage
    }
    private var rawTrigger: Trigger? {
        guard canComplete else { return nil }
        if edit == nil, !isScheduledMessage, !isCaption,
           let token = ChatSlashSyntax.completionTrigger(text: text, selection: selection),
           model.canOpenSlashCommands(inThread: rootID != nil) {
            return .init(kind: .command, token: token)
        }
        if let token = ChatMentionCompletion.trigger(text: text, selection: selection) {
            return .init(kind: .member, token: token)
        }
        if model.canBrowseHashtags(channelID), let token = ChatMentionCompletion.trigger(text: text, selection: selection, marker: "#") {
            return .init(kind: .hashtag, token: token)
        }
        if let token = ChatMentionCompletion.trigger(text: text, selection: selection, marker: ":"),
           selection.location <= token.range.location + 1 + token.query.utf16.count {
            return .init(kind: .emoji, token: token)
        }
        return nil
    }
    private func isDismissed(_ candidate: Trigger) -> Bool {
        guard let dismissed else { return false }
        if candidate.kind == .emoji, dismissed.kind == .emoji {
            // Closing a dismissed shortcode keeps the literal text and its Return behaviour.
            return candidate.token.range.location == dismissed.token.range.location && candidate.token.query == dismissed.token.query
        }
        return candidate == dismissed
    }
    private var trigger: Trigger? {
        guard let candidate = rawTrigger, !isDismissed(candidate) else { return nil }
        return candidate
    }
    private var context: Context? {
        guard let trigger, trigger.kind.needsCatalogueRead, let scope = model.mentionScope(channelID: channelID, rootID: rootID, includesPeople: trigger.kind == .member) else { return nil }
        return .init(scope: scope, kind: trigger.kind, retry: retry, editSession: edit?.session)
    }
    private var isHashtag: Bool { trigger?.kind == .hashtag }
    private var matches: [Suggestion] {
        guard let trigger else { return [] }
        if trigger.kind.needsCatalogueRead, context == nil || loadedContext != context { return [] }
        switch trigger.kind {
        case .command: return ChatSlashCommand.suggestions(in: model.availableSlashCommands, query: trigger.token.query).map(Suggestion.command)
        case .emoji: return ChatReactionKind.inlineSuggestions(trigger.token.query).map(Suggestion.emoji)
        case .member: return ChatMentionChoice.matches(members, query: trigger.token.query).map(Suggestion.member)
        case .hashtag: return ChatSearchMatch.ranked(hashtags, query: trigger.token.query).map(Suggestion.hashtag)
        }
    }
    /// Return belongs to the list only while the text is clearly an unfinished name. A hashtag can be new, and ":D" or
    /// a lone "@" is ordinary text; those need a move in the list first.
    private func returnChooses(_ matches: [Suggestion]) -> Bool {
        guard let trigger else { return false }
        if browsed == trigger { return true }
        switch trigger.kind {
        case .command: return true
        case .member: return !trigger.token.query.isEmpty
        case .hashtag: return false
        case .emoji:
            guard let start = Range(NSRange(location: trigger.token.range.location, length: 0), in: text)?.lowerBound,
                  case .emoji(let first)? = matches.first else { return false }
            return ChatReactionKind.isUnfinishedName(trigger.token.query, after: text[..<start], suggestions: [first])
        }
    }
    private func selectedIndex(in suggestions: [Suggestion]) -> Int? {
        guard let selectedID else { return returnChooses(suggestions) ? suggestions.indices.first : nil }
        return suggestions.firstIndex { $0.id == selectedID } ?? (trigger?.kind == .command ? suggestions.indices.first : nil)
    }
    private struct ScrollTarget: Equatable {
        let id: String
        let index: Int
        let includesOverflowHint: Bool
    }
    var body: some View {
        if let edit {
            composer.onExitCommand {
                guard enabled, NativeComposerText.allowsComposerAction,
                      model.activeMessageEditor == edit.owner, model.messageEditorSession(owner: edit.owner) == edit.session,
                      !model.isSavingMessageEdit else { return }
                if !key(.dismiss) { edit.cancel() }
            }
        } else if isCaption || isScheduledMessage {
            composer.onExitCommand {
                guard NativeComposerText.allowsComposerAction else { return }
                if !key(.dismiss) { onCancel?() }
            }
        } else {
            composer.sheet(item: $editingSnippet) { post in
                NativeSnippetComposer(model: model, channelID: post.channel_id, rootID: rootID, editing: post)
            }
        }
    }
    private func fitTimeline() {
        guard edit != nil, let height = editorTarget?.inlineMaximum(minimum: maximumHeight), height != windowMaximum else { return }
        windowMaximum = height
    }
    private var composer: some View {
        let account = model.accountGeneration
        let acceptsInput = {
            // The dialog owns this text and decides when its conversation has gone.
            if isCaption { return true }
            guard model.accountGeneration == account, model.selection == channelID,
                  rootID == nil || rootID == model.threadRoot?.id else { return false }
            if let edit {
                return model.activeMessageEditor == edit.owner && model.messageEditorSession(owner: edit.owner) == edit.session && !model.isSavingMessageEdit
            }
            return isScheduledMessage ? model.canManageSchedules(channelID: channelID) : !model.isEditingMessage
        }
        func handleEditorKey(_ value: NativeComposerCompletionKey) -> Bool {
            if key(value) { return true }
            guard value == .dismiss, edit == nil, !isScheduledMessage, !isCaption, acceptsInput() else { return false }
            if model.isPreparingAttachment(channelID: channelID, rootID: rootID) {
                model.cancelAttachmentPreparation()
                return true
            }
            // With nothing left to dismiss in the box, Escape closes the thread beside the conversation.
            guard model.threadRoot != nil, !model.preparingComposerAttachment else { return false }
            model.dismissThread()
            return true
        }
        let submit = returnSubmits ? onSubmit : nil
        let help = submit != nil && edit != nil
            ? NativeLocalizedStrings.text("Edit this message. Return saves, Shift-Return starts a new line and Escape cancels.") : self.help
        let matches = self.matches
        let selected = selectedIndex(in: matches)
        let announcement = announcement(matches, selected: selected)
        let scrollTarget = selected.map { ScrollTarget(id: matches[$0].id, index: $0, includesOverflowHint: matches[$0].hasMoreCommands) }
        let firstOutsideID = matches.first(where: \.outsideConversation)?.id
        let mentionNames = model.selectedChannel?.encrypted == false ? model.mentionNames : [:]
        let highlights: NativeComposerText.LiteralHighlights = { source, allowsMultiword in
            guard !insertsPlainNames, model.accountGeneration == account,
                  rootID == nil || rootID == model.threadRoot?.id else { return [] }
            return model.literalMentionHighlights(in: source, channelID: channelID, allowsMultiword: allowsMultiword)
        }
        let resolveMentions = { (source: String, range: NSRange, caret: Int) -> ChatExactMentions.PastedMentions? in
            guard !insertsPlainNames, acceptsInput() else { return nil }
            return model.resolvePastedMentions(in: source, range: range, caret: caret, channelID: channelID)
        }
        let typedMentions = { (source: String, caret: Int) -> [ChatExactMentions.TypedMention] in
            guard !insertsPlainNames, acceptsInput() else { return [] }
            return model.typedMentions(in: source, at: caret, channelID: channelID)
        }
        return VStack(alignment: .leading, spacing: 6) {
            if automaticallySizes {
                NativeComposerText(text:$text,selection:$selection,focused:focused,label:label,help:help,
                                   mentionNames:mentionNames,literalHighlights:highlights,resolvePastedMentions:resolveMentions,typedMentions:typedMentions,pastesPlainNames:insertsPlainNames,acceptsInput:acceptsInput,editorTarget:editorTarget,onAttachmentInput:onAttachmentInput,onSubmit:submit,tabMovesFocus:tabMovesFocus,returnAlwaysSubmits:returnAlwaysSubmits,onCompletionKey:handleEditorKey,onClosingEmoji:closeEmoji,onHeightChanged:{ height in
                    guard height.isFinite else { return }
                    fitTimeline()
                    if measuredHeight != height { measuredHeight = height }
                }).frame(height:min(windowMaximum ?? max(maximumHeight,initialHeight ?? 0),max(minimumHeight,measuredHeight ?? initialHeight ?? minimumHeight)))
                    .background { if edit != nil, let editorTarget { InlineEditorBounds(target: editorTarget, timelineResized: fitTimeline).allowsHitTesting(false) } }
            } else {
                NativeComposerText(text: $text, selection: $selection, focused: focused, label: label, help: help,
                                   mentionNames: mentionNames, literalHighlights: highlights, resolvePastedMentions: resolveMentions, typedMentions: typedMentions, pastesPlainNames: insertsPlainNames, acceptsInput: acceptsInput, editorTarget: editorTarget, onAttachmentInput: onAttachmentInput, onSubmit: submit, tabMovesFocus: tabMovesFocus, returnAlwaysSubmits: returnAlwaysSubmits, onCompletionKey: handleEditorKey, onClosingEmoji: closeEmoji)
                    .frame(minHeight:minimumHeight,maxHeight:maximumHeight)
            }
            if let kind = trigger?.kind, kind.needsCatalogueRead || !matches.isEmpty {
                VStack(alignment: .leading, spacing: 5) {
                    HStack {
                        Text(kind.title).font(.system(size: 12, weight: .semibold))
                        Spacer()
                        Button("Dismiss") { dismissed = trigger }.buttonStyle(.plain).font(.nativeDetail)
                    }
                    if kind.needsCatalogueRead, loading { ProgressView(isHashtag ? "Loading hashtags…" : "Loading people…").controlSize(.small) }
                    else if kind.needsCatalogueRead, failure != nil {
                        Text(isHashtag ? "Could not load hashtags." : "Could not load people.").font(.nativeDetail)
                        Button("Try again") { retry += 1 }
                    } else if matches.isEmpty {
                        Text(isHashtag ? "No matching hashtags. New tags can be sent as typed." : "No matching people").font(.nativeDetail).foregroundColor(NativeChatColors.muted)
                    } else {
                        ScrollViewReader { proxy in
                            ScrollView {
                                if kind == .command {
                                    // The catalogue is bounded. Lay out the footer with its command so
                                    // scrollTo can reveal both when a directory refresh changes its height.
                                    VStack(alignment: .leading, spacing: 2) {
                                        ForEach(Array(matches.enumerated()), id: \.element.id) { index, suggestion in
                                            VStack(alignment: .leading, spacing: 2) {
                                                suggestionButton(suggestion, selected: index == selected)
                                                if suggestion.hasMoreCommands {
                                                    Text("Type more to narrow these matches.")
                                                        .font(.nativeDetail).foregroundColor(NativeChatColors.muted)
                                                        .padding(.horizontal, 6).padding(.vertical, 4)
                                                }
                                                if case .command(let match) = suggestion, !match.command.isIntegration,
                                                   index + 1 < matches.count, case .command(let next) = matches[index + 1],
                                                   next.command.isIntegration {
                                                    Divider()
                                                }
                                            }.id(suggestion.id)
                                        }
                                    }
                                } else if kind == .emoji {
                                    NativeReactionFlow(spacing: 4) {
                                        ForEach(Array(matches.enumerated()), id: \.element.id) { index, suggestion in
                                            suggestionButton(suggestion, selected: index == selected, fillsRow: false)
                                                .id(suggestion.id)
                                        }
                                    }
                                    .onGeometryChange(for: CGSize.self) { $0.size } action: { size in
                                        emojiListHeight = size.height
                                        if let scrollTarget { proxy.scrollTo(scrollTarget.id) }
                                    }
                                } else {
                                    NativeMentionRows(items: matches, outside: \.outsideConversation, background: NativeChatColors.elevated) { index, suggestion in
                                        suggestionButton(suggestion, selected: index == selected).id(suggestion.id)
                                    }
                                }
                            }.frame(height: min(140, kind == .emoji ? emojiListHeight : CGFloat(matches.count) * (isHashtag ? 38 : 46) + (firstOutsideID == nil ? 0 : 20)))
                                .onChange(of: scrollTarget) { target in
                                    if let target { proxy.scrollTo(target.id) }
                                }
                                .onAppear {
                                    if selectedID != nil, let scrollTarget { proxy.scrollTo(scrollTarget.id) }
                                }
                        }
                        Text(returnChooses(matches) ? "Tab or Shift-Tab to browse · Return to insert · Esc to dismiss" : "Tab or Shift-Tab to browse · Esc to dismiss").font(.system(size: 10)).foregroundColor(NativeChatColors.muted)
                    }
                }.padding(10).background(NativeChatColors.elevated).clipShape(RoundedRectangle(cornerRadius: 8))
                    .accessibilityElement(children: .contain).accessibilityLabel(kind.accessibilityLabel)
                    .background {
                        if edit != nil || isCaption, let editorTarget { InlineSuggestionBounds(target: editorTarget).allowsHitTesting(false) }
                    }
            }
        }
        .task(id: context) {
            guard !Task.isCancelled else { return }
            members = []; hashtags = []; loadedContext = nil; failure = nil
            guard let current = context else { loading = false; return }
            loading = true
            do {
                switch current.kind {
                case .emoji, .command: return
                case .member:
                    let result = try await model.mentionChoices(channelID: channelID)
                    guard !Task.isCancelled, context == current else { return }
                    members = result
                case .hashtag:
                    let result = try await model.channelHashtags(channelID: channelID)
                    guard !Task.isCancelled, context == current else { return }
                    hashtags = result.sorted { $0.utf16.lexicographicallyPrecedes($1.utf16) }
                }
                loadedContext = current
                let matches = self.matches
                if selectedID == nil, returnChooses(matches) { selectedID = matches.first?.id }
            } catch {
                guard !Task.isCancelled, context == current else { return }
                failure = "Could not load people."
            }
            guard context == current else { return }; loading = false
        }
        .onChange(of: rawTrigger) { candidate in
            if dismissed != nil, candidate.map(isDismissed) != true { dismissed = nil }
        }
        .onChange(of: trigger) { current in
            if browsed != current { browsed = nil }
            let matches = self.matches
            selectedID = returnChooses(matches) ? matches.first?.id : nil
        }
        .onChange(of: announcement) { NativeAnnouncement.post($0?.text, afterTyping: $0.map { $0.trigger != browsed } ?? true) }
        .onReceive(model.returnedComposerText) { returned in
            guard edit == nil, !isCaption, !isScheduledMessage, returned.channelID == channelID, returned.rootID == rootID else { return }
            // Keep the insertion point in the text being typed.
            if returned.before.isEmpty { selection = NSRange(location: NSNotFound, length: 0) }
            else if selection.location != NSNotFound { selection.location += returned.length }
        }
        .onChange(of: channelID) { _ in selectedID = nil }
        .onChange(of: rootID) { _ in selectedID = nil }
        .onChange(of: model.accountGeneration) { _ in members = []; hashtags = []; loadedContext = nil; dismissed = nil; selectedID = nil }
    }
    private func suggestionButton(_ suggestion: Suggestion, selected: Bool, fillsRow: Bool = true) -> some View {
        Button { choose(suggestion) } label: {
            HStack(spacing: 10) {
                switch suggestion {
                case .member(let choice): NativeMentionChoiceRow(model: model, choice: choice)
                case .command(let match):
                    let command = match.command
                    VStack(alignment: .leading, spacing: 2) {
                        HStack {
                            Text(verbatim: "/" + command.name).fontWeight(.medium)
                            if let hint = command.argumentHint {
                                Text(verbatim: hint).foregroundColor(NativeChatColors.muted)
                            }
                        }.lineLimit(1)
                        Text(verbatim: command.description).font(.nativeDetail).lineLimit(1)
                    }
                case .emoji(let emoji):
                    Text(emoji.emoji).font(.system(size: 20))
                    Text(":" + emoji.rawValue + ":").font(.system(size: 13, weight: .medium))
                        .lineLimit(1).truncationMode(.middle)
                case .hashtag(let tag):
                    Text("#" + tag).font(.system(size: 13, weight: .medium))
                }
                if fillsRow { Spacer() }
            }.padding(6).contentShape(Rectangle())
                .background(selected ? NativeChatColors.selected : Color.clear)
                .clipShape(RoundedRectangle(cornerRadius: 5))
        }.buttonStyle(.plain)
            .accessibilityLabel(suggestionLabel(suggestion))
            .accessibilityAddTraits(selected ? .isSelected : [])
    }
    private struct Announcement: Equatable { let trigger: Trigger; let text: String }
    /// The keyboard stays in the text, so VoiceOver has to be told about the list and the choice in it.
    private func announcement(_ matches: [Suggestion], selected: Int?) -> Announcement? {
        guard let trigger, !matches.isEmpty else { return nil }
        let choice = selected.map { suggestionLabel(matches[$0]) }
        if browsed == trigger, let choice { return .init(trigger: trigger, text: choice) }
        let list = NativeLocalizedStrings.text(trigger.kind.accessibilityLabel) + ", " + NativeLocalizedStrings.count("%lld results", Int64(matches.count))
        return .init(trigger: trigger, text: [list, choice].compactMap { $0 }.joined(separator: ", "))
    }
    private func suggestionLabel(_ suggestion: Suggestion) -> String {
        switch suggestion {
        case .command(let match): return "/" + match.command.name + ", " + match.command.description
        case .member(let choice): return model.mentionLabel(choice)
        case .emoji(let emoji): return "Insert emoji " + emoji.displayName
        case .hashtag(let tag): return "Insert hashtag " + tag
        }
    }
    private func choose(_ suggestion: Suggestion) {
        guard enabled, NativeComposerText.allowsComposerAction, let trigger, let current = matches.first(where: { $0.id == suggestion.id }) else { return }
        let edit: ChatComposerEdit.Result?
        switch current {
        case .command(let match):
            guard case .command(let offered) = suggestion, offered.command == match.command else { return }
            edit = ChatSlashSyntax.insert(match.command, trigger: trigger.token, text: text, selection: selection, known: model.availableSlashCommands.map(\.name))
        case .member(let choice):
            guard let channel = model.selectedChannel, channel.id == channelID, channel.is_joined != false else { return }
            edit = ChatMentionCompletion.insert(choice, encrypted: channel.encrypted || insertsPlainNames, trigger: trigger.token, text: text, selection: selection)
        case .emoji(let emoji):
            edit = ChatMentionCompletion.insert(emoji, trigger: trigger.token, text: text, selection: selection)
            model.emojiPreferences.record(emoji)
        case .hashtag(let tag): edit = ChatMentionCompletion.insert(hashtag: tag, trigger: trigger.token, text: text, selection: selection)
        }
        guard let edit else { return }
        text = edit.text; selection = edit.selection; focused.wrappedValue = true
    }
    private func closeEmoji(_ source: String, _ caret: NSRange) -> (NSRange, ChatReactionKind)? {
        guard canComplete, let token = ChatMentionCompletion.trigger(text: source, selection: caret, marker: ":"),
              !isDismissed(Trigger(kind: .emoji, token: token)),
              token.range.location + 1 + token.query.utf16.count == caret.location,
              let emoji = ChatReactionKind.visibleInlineEmoji(named: token.query) else { return nil }
        model.emojiPreferences.record(emoji)
        return (NSRange(location: token.range.location, length: caret.location - token.range.location), emoji)
    }
    private func pageHistory(_ key: NativeComposerCompletionKey) -> Bool {
        guard key == .previousPage || key == .nextPage, canComplete else { return false }
        return paging?.reader?.pageFromComposer(forward: key == .nextPage) ?? false
    }
    private func key(_ value: NativeComposerCompletionKey) -> Bool {
        guard let trigger else {
            if value == .previous, edit == nil, !isScheduledMessage, !isCaption, text.isEmpty, canComplete,
               let post = model.lastEditablePost(channelID: channelID, rootID: rootID) {
                if post.file_props?.is_snippet == true { editingSnippet = post }
                else { model.requestInlineComposerEdit(post, rootID: rootID) }
                return true
            }
            return pageHistory(value)
        }
        let matches = self.matches
        if !trigger.kind.needsCatalogueRead && matches.isEmpty { return pageHistory(value) }
        if value == .dismiss || value == .caretMoved { dismissed = trigger; return true }
        if value == .accept, !returnChooses(matches) { return false }
        // Return belongs to a list that is still loading, so it must not send an unfinished name.
        if value == .accept, returnSubmits, trigger.kind.needsCatalogueRead, let context, loadedContext != context, failure == nil { return true }
        guard (!trigger.kind.needsCatalogueRead || (!loading && failure == nil)), !matches.isEmpty else {
            return value == .accept && selectedID != nil
        }
        let selected = selectedIndex(in: matches)
        if (value == .left || value == .right) && trigger.kind != .emoji { return false }
        if value != .accept { browsed = trigger }
        switch value {
        case .next, .tab, .right:
            selectedID = matches[((selected ?? -1) + 1) % matches.count].id
        case .previous, .left:
            selectedID = matches[((selected ?? 0) + matches.count - 1) % matches.count].id
        case .backtab:
            selectedID = matches[selected.map { ($0 + matches.count - 1) % matches.count } ?? 0].id
        case .previousPage, .nextPage:
            let rows: [String?] = matches.flatMap { $0.hasMoreCommands ? [$0.id, nil] : [$0.id] }
            let pageSize = trigger.kind == .member ? 6 : 8
            selectedID = ChatSuggestionNavigation.selection(in: rows, from: matches[selected ?? 0].id,
                                                            moving: value == .nextPage ? pageSize : -pageSize)
        case .accept:
            if let selected { choose(matches[selected]) }
        case .dismiss, .caretMoved: break
        }
        return true
    }
}

/// Reveal a newly opened or resized list once the enclosing timeline has laid out its row.
private struct InlineSuggestionBounds: NSViewRepresentable {
    let target: NativeComposerText.EditorTarget

    func makeNSView(context: Context) -> Marker { Marker() }
    func updateNSView(_ view: Marker, context: Context) { view.target = target }

    final class Marker: NSView {
        weak var target: NativeComposerText.EditorTarget?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window != nil { revealAfterLayout() }
        }
        override func setFrameSize(_ newSize: NSSize) {
            let resized = newSize != frame.size
            super.setFrameSize(newSize)
            if resized { revealAfterLayout() }
        }
        private func revealAfterLayout() {
            DispatchQueue.main.async { [weak self] in
                guard let self, window != nil, !bounds.isEmpty else { return }
                target?.revealSuggestions(self)
            }
        }
    }
}

/// Keeps the insertion point in view when an inline editor grows past the edge of the timeline.
private struct InlineEditorBounds: NSViewRepresentable {
    let target: NativeComposerText.EditorTarget
    let timelineResized: () -> Void

    func makeNSView(context: Context) -> Marker { Marker() }
    func updateNSView(_ view: Marker, context: Context) { view.target = target; view.timelineResized = timelineResized }

    final class Marker: NSView {
        weak var target: NativeComposerText.EditorTarget?
        var timelineResized: (() -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            NotificationCenter.default.removeObserver(self)
            guard window != nil, let clip = enclosingScrollView?.contentView else { return }
            clip.postsFrameChangedNotifications = true
            NotificationCenter.default.addObserver(self, selector: #selector(timelineFrameChanged), name: NSView.frameDidChangeNotification, object: clip)
        }
        @objc private func timelineFrameChanged() { DispatchQueue.main.async { [weak self] in self?.timelineResized?() } }

        override func setFrameSize(_ newSize: NSSize) {
            let grew = newSize.height > frame.height && frame.height > 0
            super.setFrameSize(newSize)
            if newSize.height > 0 { target?.fieldHeight = newSize.height }
            guard grew else { return }
            // The timeline gives the row its new height in the turn after this layout.
            DispatchQueue.main.async { DispatchQueue.main.async { [weak self] in self?.target?.revealInsertionPoint() } }
        }
    }
}
