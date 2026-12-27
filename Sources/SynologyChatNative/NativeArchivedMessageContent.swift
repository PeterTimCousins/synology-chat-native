import AppKit
import SwiftUI

extension NativeChatPreviewModel {
    func archiveLinkCards(_ post: ChatPost, archive: ChatArchive) -> [ChatIndexedLinkPreview] {
        guard connected, canReadArchive(archive), !archive.props.channel.encrypted, post.channel_id == archive.props.channel.id else { return [] }
        return ChatLinkPreviewPolicy.cards(in: post, hidden: hidesLinkPreviews)
    }

    /// The archived conversation may be closed, so access follows the archive and not the live channel.
    func archiveLinkReview(_ post: ChatPost, archive: ChatArchive, destination: URL) -> ChatArchiveLinkReview? {
        guard connected, canReadArchive(archive), post.channel_id == archive.props.channel.id,
              ChatMessageLinks.messageURL(destination.absoluteString) == destination,
              ChatArchivedMessage.destinations(post, text: archiveMessageText(post, archive: archive),
                                               cards: archiveLinkCards(post, archive: archive)).contains(destination) else { return nil }
        let flagged = post.props?.safe_url == false
        return .init(archive: archive, post: post, destination: destination, accountGeneration: accountGeneration, archiveEpoch: archiveContentEpoch,
                     requiresConfirmation: flagged || ChatMessageLinks.isDisguised(destination, in: archiveMessageText(post, archive: archive)) || ChatMessageLinks.applicationURL(destination.absoluteString) != nil, flaggedByServer: flagged)
    }

    /// A confirmation can stay open while the account changes or the archive locks, so check again here.
    func openArchiveLink(_ review: ChatArchiveLinkReview, open: (URL) -> Bool = { NSWorkspace.shared.open($0) }) -> Bool {
        guard review.accountGeneration == accountGeneration,
              !review.archive.props.channel.encrypted || review.archiveEpoch == archiveContentEpoch,
              archiveLinkReview(review.post, archive: review.archive, destination: review.destination) != nil else { return false }
        return open(review.destination)
    }
}

/// Opens web links in archived content and searches the archive for a hashtag. Everything else, such as a mention, stays inactive.
struct NativeArchiveLinkOpening: ViewModifier {
    let post: ChatPost
    let archive: ChatArchive
    @ObservedObject var model: NativeChatPreviewModel
    var searchHashtag: ((String) -> Void)?
    @State private var review: ChatArchiveLinkReview?
    @State private var failure: String?

    func body(content: Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            content
            if let failure { Text(verbatim: failure).font(.caption).foregroundColor(NativeChatColors.warning) }
        }
        .environment(\.openURL, OpenURLAction { destination in
            failure = nil
            if let tag = ChatHashtags.tag(from: destination) {
                guard let searchHashtag, model.canReadArchive(archive) else { return .discarded }
                searchHashtag(tag)
                return .handled
            }
            guard let url = ChatMessageLinks.messageURL(destination.absoluteString),
                  let item = model.archiveLinkReview(post, archive: archive, destination: url) else { return .discarded }
            if item.requiresConfirmation { review = item } else { perform(item) }
            return .handled
        })
        .alert(ChatMessageLinkPresentation.title(review?.destination, flagged: review?.flaggedByServer != false), isPresented: Binding(get: { review != nil }, set: { if !$0 { review = nil } }), presenting: review) { item in
            Button("Cancel", role: .cancel) { review = nil }
            Button(ChatMessageLinkPresentation.action(item.destination)) { review = nil; perform(item) }
        } message: { item in Text(ChatMessageLinkPresentation.message(item.destination, flagged: item.flaggedByServer)) }
        .onChange(of: model.connected) { if !$0 { review = nil } }
        .onChange(of: model.accountGeneration) { _ in review = nil }
        .onChange(of: model.archiveContentEpoch) { _ in if archive.props.channel.encrypted { review = nil } }
    }

    private func perform(_ item: ChatArchiveLinkReview) {
        if !model.openArchiveLink(item) {
            failure = NativeLocalizedStrings.text("The link could not be opened. Try again.")
        }
    }
}

/// The body of an archived message, shared by the archive reader and archive search.
struct NativeArchivedMessageContent: View {
    let post: ChatPost
    let archive: ChatArchive
    @ObservedObject var model: NativeChatPreviewModel
    var searchHashtag: ((String) -> Void)?
    /// The server cannot search encrypted text.
    private var hashtagSearch: ((String) -> Void)? { archive.props.channel.encrypted ? nil : searchHashtag }

    var body: some View {
        let text = model.archiveMessageText(post, archive: archive)
        let readable = model.canReadArchive(archive)
        VStack(alignment: .leading, spacing: 8) {
            if let sticker = readable ? ChatArchivedMessage.stickerName(post, text: text) : nil {
                NativeStickerImage(assets: model.stickers, name: sticker, size: 140)
            } else if !text.isEmpty {
                NativeArchiveMessageText(text: text, model: model, hashtagLinks: hashtagSearch != nil)
            }
            if readable {
                if post.isDeletedPoll {
                    Text("This poll is no longer available.").font(.callout).foregroundColor(NativeChatColors.muted)
                } else if let poll = ChatChannelPreviewContent.poll(post) {
                    NativeArchivedPoll(poll: poll, model: model)
                }
                NativeMessageSafetyNotice(post: post)
                attachments
                ForEach(model.archiveLinkCards(post, archive: archive)) { card in
                    NativeArchivedLinkCard(preview: card.preview) { await model.archiveLinkImage(post, archive: archive, preview: card.preview) }
                }
                NativeReadOnlyHashtags(tags: post.hashtags_additional ?? [], model: model, open: hashtagSearch)
                NativeReadOnlyReactions(reactions: post.reactions ?? [], model: model)
            }
        }
        .modifier(NativeArchiveLinkOpening(post: post, archive: archive, model: model, searchHashtag: hashtagSearch))
    }

    private var attachments: some View {
        ForEach(ChatArchivedMessage.attachments(post)) { item in
            VStack(alignment: .leading, spacing: 10) {
                if !item.text.isEmpty { NativeArchiveMessageText(text: item.text, model: model, hashtagLinks: hashtagSearch != nil) }
                if !item.actions.isEmpty {
                    NativeReactionFlow {
                        ForEach(item.actions) { action in
                            Button(action: {}) { Text(verbatim: action.text).lineLimit(3) }.buttonStyle(.bordered).disabled(true)
                        }
                    }.help("Actions are not available in archived messages.")
                }
            }.padding(12).frame(maxWidth: 480, alignment: .leading).background(NativeChatColors.elevated).clipShape(RoundedRectangle(cornerRadius: 8))
        }
    }
}

/// The stored page title, description and picture.
private struct NativeArchivedLinkCard: View {
    let preview: ChatLinkPreview
    let loadImage: () async -> NSImage?
    @State private var image: NSImage?
    @Environment(\.openURL) private var openURL

    var body: some View {
        if let destination = preview.url.flatMap(ChatMessageLinks.webURL) {
            let title = preview.title.flatMap { $0.isEmpty ? nil : $0 } ?? destination.absoluteString
            Button { openURL(destination) } label: {
                VStack(alignment: .leading, spacing: 4) {
                    Label { Text(verbatim: destination.host ?? "") } icon: { Image(systemName: "globe") }
                        .font(.caption).foregroundColor(NativeChatColors.muted)
                    Text(verbatim: title).font(.callout.weight(.semibold)).lineLimit(2)
                    if let description = preview.description, !description.isEmpty {
                        Text(verbatim: description).font(.caption).foregroundColor(NativeChatColors.muted).lineLimit(3)
                    }
                    if let image {
                        Image(nsImage: image).resizable().scaledToFit().frame(maxWidth: 456, maxHeight: 220, alignment: .leading)
                            .clipShape(RoundedRectangle(cornerRadius: 6)).accessibilityHidden(true)
                    }
                }.padding(12).frame(maxWidth: 480, alignment: .leading).background(NativeChatColors.elevated)
                    .clipShape(RoundedRectangle(cornerRadius: 8)).contentShape(Rectangle())
            }.buttonStyle(.plain).help(destination.absoluteString)
                .accessibilityLabel(NativeLocalizedStrings.object("Open website: %@", title))
                .task { if image == nil { image = await loadImage() } }
        }
    }
}

/// Final results only. Voting, adding options and closing are not offered in an archive.
private struct NativeArchivedPoll: View {
    let poll: ChatPoll
    @ObservedObject var model: NativeChatPreviewModel
    @Environment(\.openURL) private var openURL
    @State private var expanded = false

    var body: some View {
        let results = poll.results(at: model.scheduleNow)
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Label("Poll results", systemImage: "chart.bar.xaxis").foregroundColor(NativeChatColors.accent)
                if poll.options.anonymous { Text("Anonymous") }
                if poll.options.expire_at > 0 {
                    Text(verbatim: NativeLocalizedStrings.object("Closing date: %@", model.formattedDate(Date(timeIntervalSince1970: poll.options.expire_at / 1000))))
                }
            }.font(.caption).foregroundColor(NativeChatColors.muted)
            ForEach(expanded ? results : Array(results.prefix(3))) { result in
                VStack(alignment: .leading, spacing: 4) {
                    NativePollResultRow(result: result, lineLimit: expanded ? nil : 2)
                    NativePollChoiceLinks(text: result.choice.text) { openURL($0) }
                    if expanded, !poll.options.anonymous, let voters = result.choice.voters, !voters.isEmpty {
                        Text(verbatim: voters.map { model.names[$0] ?? "User \($0)" }.joined(separator: ", ")).font(.caption).foregroundColor(NativeChatColors.muted)
                    }
                }
            }
            HStack {
                Text(poll.totalLabel).font(.caption).foregroundColor(NativeChatColors.muted)
                Spacer()
                if results.count > 3 || !poll.options.anonymous {
                    Button(expanded ? "Show less" : "View results") { expanded.toggle() }.buttonStyle(NativeLinkButtonStyle()).font(.caption)
                }
            }
        }.padding(12).frame(maxWidth: 480, alignment: .leading).background(NativeChatColors.elevated).clipShape(RoundedRectangle(cornerRadius: 10))
    }
}
