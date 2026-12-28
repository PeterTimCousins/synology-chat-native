import SwiftUI

extension NativeChatPreviewModel {
    /// Search, saved, pinned, thread and reminder lists keep their own copies of a message, so
    /// access is checked again whenever one is drawn.
    func canShowMessageSummary(_ post: ChatPost) -> Bool {
        connected && post.id > 0 && !post.hasDeletedSource(in: deletedPostIDs) && canRead(post.channel_id)
    }

    /// The message on plain lines, for places that show only text: people by name and emoji as emoji.
    func plainMessageText(_ post: ChatPost) -> String {
        let text = messageText(post)
        return post.type == "system" ? text : ChatMessageFormatting.plainText(text, mentions: mentionNames)
    }
}

extension ChatMessageFormatting {
    static func plainText(_ text: String, mentions: [Int64: String]) -> String {
        func lines(_ blocks: [Block]) -> [String] {
            blocks.flatMap { block in
                if let children = block.children { return lines(children) }
                if block.kind == .code { return [block.text.trimmingCharacters(in: .newlines)] }
                return [String(inline(block.text, mentions: mentions, hashtagLinks: false).characters).trimmingCharacters(in: .whitespacesAndNewlines)]
            }
        }
        return lines(blocks(text)).filter { !$0.isEmpty }.joined(separator: "\n")
    }
}

/// A message shown outside its conversation: in search, saved and pinned messages, threads,
/// reminders and the forward dialog. It never votes, reacts or triggers an integration.
struct NativeMessageSummary: View {
    let post: ChatPost
    @ObservedObject var model: NativeChatPreviewModel
    var openImage: () -> Void = {}
    var openDocument: (() -> Void)? = nil
    /// While this is set the message stays short, and Show more calls it.
    var expandExcerpt: (() -> Void)? = nil
    var hashtagAction: NativeHashtagAction = .summary(open: nil)
    /// A dialog about the message shows its attachment without opening or saving it.
    var offersFileActions = true
    var maximumImageWidth: CGFloat = 400
    /// A poll can only be opened in the selected conversation. Elsewhere this goes to it first.
    var showPollInConversation: (() -> Void)? = nil
    /// The poll window can jump to the message, which this list would otherwise keep covering.
    var closeList: (() -> Void)? = nil

    var body: some View {
        if model.canShowMessageSummary(post) {
            VStack(alignment: .leading, spacing: 10) {
                if post.type == "file" {
                    attachment
                    text
                } else {
                    text
                    if post.isDeletedPoll {
                        Text("This poll is no longer available.").font(.callout).foregroundColor(NativeChatColors.muted)
                    } else if post.type == "vote", let poll = post.props?.vote {
                        NativePollSummary(post: post, poll: poll, model: model, offersOpening: offersFileActions,
                                          showInConversation: showPollInConversation, closeList: closeList)
                    }
                    attachment
                }
                NativeMessageSafetyNotice(post: post)
                if !model.botAttachments(for: post).isEmpty {
                    NativeBotAttachmentsView(post: post, model: model, interactive: false)
                        .modifier(NativeSummaryHeightLimit(height: 170, expand: expandExcerpt))
                }
                if let preview = model.linkPreviews(for: post).first {
                    NativeLinkPreviewCard(post: post, item: preview, model: model, allowsHiding: false, showsCopyMenu: true)
                }
                annotations
            }
        } else {
            Label(model.isEncryptedConversation(post.channel_id) && !post.hasDeletedSource(in: model.deletedPostIDs)
                  ? "Encrypted message" : "Message no longer available", systemImage: "lock")
                .font(.callout).foregroundColor(NativeChatColors.muted)
        }
    }

    @ViewBuilder private var text: some View {
        if post.type == "system" {
            Text(verbatim: model.systemEventText(post)).foregroundColor(NativeChatColors.muted)
        } else if post.type == "sticker" {
            if let name = model.stickerName(post) { NativeStickerImage(assets: model.stickers, name: name, size: 120) }
            else { Label("Sticker unavailable", systemImage: "face.smiling").foregroundColor(NativeChatColors.muted) }
        } else if !post.message.isEmpty {
            NativeMessageText(post: post, model: model, expandExcerpt: expandExcerpt, hashtagAction: hashtagAction, closeList: closeList)
        } else if post.type != "file", post.type != "vote", model.botAttachments(for: post).isEmpty {
            Text("Conversation event").font(.callout).foregroundColor(NativeChatColors.muted)
        }
    }

    @ViewBuilder private var attachment: some View {
        if model.canReadCollectionImage(post) {
            if offersFileActions {
                NativeMessagePhoto(post: post, model: model, openLabel: "Open image: " + model.attachmentName(post), open: openImage)
                    .frame(maxWidth: maximumImageWidth, alignment: .leading)
            } else {
                NativeImageThumbnail(post: post, model: model)
                    .frame(maxWidth: maximumImageWidth, alignment: .leading).allowsHitTesting(false)
            }
            if offersFileActions { NativeSaveResult(post: post, model: model) }
        } else if post.type == "file" || (post.file_props?.name?.isEmpty == false && model.canSaveAttachment(post)) {
            HStack(spacing: 10) {
                Image(systemName: post.file_props?.is_image == true ? "photo" : "doc").foregroundColor(NativeChatColors.accent)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: model.attachmentName(post)).font(.callout.weight(.medium)).lineLimit(1).truncationMode(.middle)
                    if let size = post.file_props?.size, size >= 0 {
                        Text(verbatim: ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
                            .font(.caption).foregroundColor(NativeChatColors.muted)
                    }
                }
                Spacer()
                if offersFileActions {
                    if let openDocument, model.canPreviewCollectionDocument(post) || model.canPreviewDocument(post) {
                        Button(model.documentKind(post)?.isMedia == true ? "Play" : "Preview", action: openDocument)
                            .buttonStyle(NativeToolbarButtonStyle())
                            .accessibilityLabel((model.documentKind(post)?.isMedia == true ? "Play " : "Preview ") + model.attachmentName(post))
                    }
                    if model.downloading.contains(post.id) {
                        ProgressView().controlSize(.small)
                        Button("Cancel save") { NativeCancelSaveClick.perform { model.cancelDownload(postID: post.id) } }.buttonStyle(NativeToolbarButtonStyle())
                    } else if post.file_props?.name?.isEmpty == false {
                        Button("Save") { Task { await model.saveAttachment(post) } }.buttonStyle(NativeToolbarButtonStyle())
                            .accessibilityHint(Text(verbatim: model.attachmentName(post)))
                            .disabled(!model.canStartSavingAttachment(post))
                    }
                }
            }.padding(10).background(NativeChatColors.elevated.opacity(0.6)).clipShape(RoundedRectangle(cornerRadius: 8))
            if offersFileActions { NativeSaveResult(post: post, model: model) }
        }
    }

    @ViewBuilder private var annotations: some View {
        let tags = model.canViewPostHashtags(post) ? post.hashtags_additional ?? [] : []
        let reactions = post.reactions ?? []
        if !tags.isEmpty || !reactions.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                NativeReadOnlyHashtags(tags: tags, model: model)
                NativeReadOnlyReactions(reactions: reactions, model: model)
            }.modifier(NativeSummaryHeightLimit(height: 64, expand: expandExcerpt))
        }
    }
}

/// Tags people added to a message. Without `open` they are plain text.
struct NativeReadOnlyHashtags: View {
    let tags: [ChatAdditionalHashtag]
    @ObservedObject var model: NativeChatPreviewModel
    var open: ((String) -> Void)?

    var body: some View {
        let tags = tags.filter { ChatHashtags.valid($0.hashtag) }
        if !tags.isEmpty {
            NativeReactionFlow {
                ForEach(tags) { tag in
                    Group {
                        if let open {
                            Button { open(tag.hashtag) } label: { Text(verbatim: "#" + tag.hashtag) }.buttonStyle(.plain)
                                .accessibilityLabel(Text(verbatim: "#" + tag.hashtag))
                        } else { Text(verbatim: "#" + tag.hashtag) }
                    }.font(.caption).foregroundColor(NativeChatColors.accent)
                        .help("Added by " + (tag.user_id.flatMap { model.names[$0] } ?? "Unknown user"))
                }
            }
        }
    }
}

/// Who reacted, without a way to add or remove a reaction.
struct NativeReadOnlyReactions: View {
    let reactions: [ChatReaction]
    @ObservedObject var model: NativeChatPreviewModel

    var body: some View {
        let groups = ChatReactionDetails(reactions).groups
        if !groups.isEmpty {
            NativeReactionFlow {
                ForEach(groups) { group in
                    let kind = ChatReactionKind(rawValue: group.id)
                    let people = group.userIDs.map { model.names[$0] ?? "User \($0)" }.joined(separator: ", ")
                    let count = NativeLocalizedStrings.count("%lld reactions", Int64(group.userIDs.count))
                    let label: String = [kind?.displayName ?? group.id, count, people].joined(separator: ", ")
                    HStack(spacing: 4) {
                        if let kind { Text(verbatim: kind.emoji) } else { NativeStickerImage(assets: model.stickers, name: group.id, size: 20) }
                        Text(verbatim: "\(group.userIDs.count)")
                    }
                    .font(.system(size: 12, weight: .medium)).padding(.horizontal, 8).padding(.vertical, 4)
                    .background(NativeChatColors.elevated).clipShape(RoundedRectangle(cornerRadius: 7))
                    .help(people)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(label)
                    .accessibilityAddTraits(.isStaticText)
                }
            }
        }
    }
}

/// Keeps one long message from filling a list until the person asks for all of it.
struct NativeSummaryHeightLimit: ViewModifier {
    let height: CGFloat
    let expand: (() -> Void)?
    @State private var fullHeight: CGFloat = 0

    @ViewBuilder func body(content: Content) -> some View {
        if let expand {
            VStack(alignment: .leading, spacing: 4) {
                content.fixedSize(horizontal: false, vertical: true)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { fullHeight = $0 }
                    .frame(maxHeight: height, alignment: .topLeading)
                    .fixedSize(horizontal: false, vertical: true)
                    .clipped().contentShape(Rectangle())
                if fullHeight > height + 0.5 {
                    NativeMessageTextButton(title: "Show more", action: expand).fixedSize()
                }
            }
        } else { content }
    }
}

/// Short content keeps its own height. Taller content scrolls, so a form below it stays on screen.
struct NativeCappedMessage<Content: View>: View {
    let height: CGFloat
    @ViewBuilder let content: () -> Content

    var body: some View {
        // One copy of the message for every height. Swapping copies as a picture arrives would discard and load it again without end.
        ScrollView { content().frame(maxWidth: .infinity, alignment: .leading) }
            .frame(maxHeight: height, alignment: .topLeading)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// The image and document viewers a list opens for its own rows. They close when the message is
/// deleted or the list goes away; the model closes them when the file changes or access is lost.
struct NativeListPreviews: ViewModifier {
    @ObservedObject var model: NativeChatPreviewModel
    let owner: UUID
    let sourceContextLabel: String
    let closeList: () -> Void

    private var showsImage: Bool { model.searchImageOwner == owner && model.imageViewerPost != nil }
    private var showsDocument: Bool {
        (model.searchDocumentOwner == owner || model.collectionDocumentOwner == owner) && model.documentPreviewIsPresented
    }

    func body(content: Content) -> some View {
        content
            .onReceive(model.collectionChanges) { model.closeCollectionPreviews(owner: owner, changed: $0) }
            .onChange(of: model.accountGeneration) { _ in model.closeCollectionPreviews(owner: owner) }
            .onDisappear { model.closeCollectionPreviews(owner: owner) }
            .sheet(isPresented: Binding(get: { showsImage }, set: { if !$0, showsImage { model.closeImageViewer() } })) {
                NativeImageViewer(model: model, didJumpToSource: closeList, sourceContextLabel: sourceContextLabel)
            }
            .sheet(isPresented: Binding(get: { showsDocument }, set: { if !$0, showsDocument { model.closeDocumentPreview() } })) {
                NativeDocumentPreview(model: model, didJumpToSource: closeList, sourceContextLabel: sourceContextLabel)
            }
    }
}
