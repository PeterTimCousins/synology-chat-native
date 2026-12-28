import AppKit
import SwiftUI

struct NativeMessageSafetyNotice: View {
    let post: ChatPost

    var body: some View {
        if post.props?.safe_url == false {
            Label("Synology flagged a link in this message as unsafe.", systemImage: "exclamationmark.shield")
                .font(.caption).foregroundColor(NativeChatColors.warning)
        }
    }
}

enum NativeHashtagAction {
    case message
    case summary(open: ((NativeHashtagDestination) -> Void)?)
    /// A search opened from here would cover or replace unfinished work.
    case inactive
}

struct NativeMessageText: View {
    let post: ChatPost
    var textOverride: String? = nil
    @ObservedObject var model: NativeChatPreviewModel
    var requestedLink: Binding<NativeInlineLink?> = .constant(nil)
    var inThread = false
    var expandExcerpt: (() -> Void)? = nil
    var hashtagAction: NativeHashtagAction = .message
    /// The list this text is shown in, when a jump to a message would leave it in the way.
    var closeList: (() -> Void)? = nil
    var mentionProfile: Binding<Int64?>?
    @StateObject private var website = NativeMessageWebsiteOpening()
    // AppKit restores the read-only field editor over a link when its sheet closes.
    // Recreate the selectable text so that the next link can receive its click.
    @State private var textPresentation = 0
    @State private var hashtagDestination: NativeHashtagDestination?
    @State private var calendarDestination: ChatDateLinks.Selection?
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Group {
                if let expandExcerpt {
                    formattedBlocks.modifier(NativeMessageExcerpt(lines: post.type == "file" ? 1 : 2, expand: expandExcerpt))
                } else if inThread, let lines = model.threadExcerptLines(for: post) {
                    let reader = model.nativeThreadViewportToken
                    formattedBlocks.modifier(NativeMessageExcerpt(lines: lines) {
                        model.expandThreadMessage(post, reader: reader)
                    })
                } else {
                    formattedBlocks
                }
            }.id(textPresentation).frame(maxWidth: .infinity, alignment: .leading)
                .environment(\.openURL, OpenURLAction(handler: openDestination))
                .onChange(of: requestedLink.wrappedValue) { link in
                    guard let link else { return }
                    requestedLink.wrappedValue = nil
                    _ = openDestination(link.destination)
                }
            NativeMessageWebsiteFeedback(opening:website,model:model)
        }
        .task(id: model.accountGeneration) { if textOverride == nil { await model.ensureCalendarDetection() } }
        .sheet(item: $calendarDestination, onDismiss: { textPresentation += 1 }) { date in NativeCalendarEventView(model: model, post: post, detected: date) }
        .sheet(item: $hashtagDestination, onDismiss: { textPresentation += 1 }) { tag in NativeMessageSearchView(model:model,hashtag:tag.name,fixedChannelID:tag.channelID,didOpenMessage:closeList) }
        .onChange(of: mentionProfile?.wrappedValue) { id in
            if id == nil { textPresentation += 1 }
        }
        .onChange(of:model.connected) { connected in if !connected { hashtagDestination = nil; calendarDestination = nil } }
        .onDisappear { website.clear(); hashtagDestination = nil; calendarDestination = nil }
    }

    private var hashtagChannelID: Int64? {
        switch hashtagAction {
        case .message:
            return model.canBrowseHashtags(post.channel_id) ? post.channel_id : nil
        case .summary:
            guard model.canReadSearchResult(post), let selected = model.selection,
                  model.canSearchConversation(selected) else { return nil }
            return selected
        case .inactive: return nil
        }
    }

    private var formattedBlocks: some View {
        let blocks = ChatMessageFormatting.blocks(textOverride ?? model.messageText(post))
        var inConversation = false
        if case .message = hashtagAction { inConversation = true }
        let large = textOverride == nil && inConversation && ChatMessageFormatting.isOnlyEmoji(blocks)
        return VStack(alignment: .leading, spacing: 3) {
            ForEach(Array(ChatMessageFormatting.passages(blocks).enumerated()), id: \.offset) { item in
                NativeFormattedMessageBlock(block: item.element.block, following: item.element.following, mentions: model.mentionNames, hashtagLinks: textOverride == nil && hashtagChannelID != nil, calendarLinks: textOverride == nil && model.calendarDetection == true && model.canReviewCalendarEvent(post),
                    profileIDs: mentionProfile != nil && textOverride == nil ? model.mentionProfileIDs(for: post) : [], sent: post.date)
            }
        }.lineSpacing(3).font(large ? .system(size: 32) : nil)
    }

    private func openDestination(_ destination: URL) -> OpenURLAction.Result {
        if let id = ChatMentions.userID(from: destination) {
            guard let mentionProfile, textOverride == nil, model.mentionProfileIDs(for: post).contains(id),
                  ChatMentions.contains(id, in: model.messageText(post)) else { return .discarded }
            mentionProfile.wrappedValue = id
            return .handled
        }
        if let date = ChatDateLinks.selection(destination) {
            guard textOverride == nil, model.calendarDetection == true, model.canReviewCalendarEvent(post) else { return .discarded }
            calendarDestination = date
            return .handled
        }
        if let tag = ChatHashtags.tag(from: destination) {
            guard textOverride == nil, let channelID = hashtagChannelID else { return .discarded }
            let target = NativeHashtagDestination(name: tag, channelID: channelID)
            if case .summary(let open?) = hashtagAction { open(target) }
            else { hashtagDestination = target }
            return .handled
        }
        guard model.connected, model.canRead(post.channel_id),
              let url = ChatMessageLinks.messageURL(destination.absoluteString) else { return .discarded }
        website.begin(model: model, post: post, destination: url, source: textOverride.map { .botText($0) } ?? .body)
        return .handled
    }
}

private struct NativeMessageExcerpt: ViewModifier {
    let lines: Int
    let expand: () -> Void
    @State private var fullHeight: CGFloat = 0
    @State private var measuredLimit: CGFloat?

    func body(content: Content) -> some View {
        // Quoted and code lines sit a little lower than plain ones. The extra room ends above the letters of the next line.
        let limit = (measuredLimit ?? CGFloat(lines) * 17 + CGFloat(lines - 1) * 3) + NativeExcerptLayout.room
        NativeExcerptLayout {
            NativeExcerptClip {
                content.fixedSize(horizontal: false, vertical: true)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { fullHeight = $0 }
            }.clipped().contentShape(Rectangle())
            // Holds the place of the button, so the row has its final height before the text has been drawn.
            NativeMessageTextButton(title: "Show more", action: {}).fixedSize()
                .hidden().accessibilityHidden(true).allowsHitTesting(false).disabled(true)
            Text(verbatim: Array(repeating: "M", count: lines).joined(separator: "\n")).lineSpacing(3).fixedSize()
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { measuredLimit = $0 }
                .hidden().accessibilityHidden(true).allowsHitTesting(false)
        }.overlay(alignment: .bottomLeading) {
            if fullHeight > limit + 0.5 {
                NativeMessageTextButton(title: "Show more", action: expand).fixedSize()
            }
        }
    }
}

/// Shows as much of its content as the proposed height allows.
private struct NativeExcerptClip: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let size = subviews.first?.sizeThatFits(.init(width: proposal.width, height: nil)) else { return .zero }
        return CGSize(width: size.width, height: min(size.height, proposal.height ?? size.height))
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: .init(width: proposal.width, height: nil))
    }
}

/// The excerpt, room for its button when text is left out, and a hidden ruler of the allowed lines.
private struct NativeExcerptLayout: Layout {
    static let room: CGFloat = 5, spacing: CGFloat = 4

    private func measure(_ width: CGFloat?, _ subviews: Subviews) -> (text: CGSize, button: CGSize?) {
        let limit = subviews[2].sizeThatFits(.unspecified).height + Self.room
        let full = subviews[0].sizeThatFits(.init(width: width, height: nil))
        guard full.height > limit + 0.5 else { return (full, nil) }
        return (CGSize(width: full.width, height: limit), subviews[1].sizeThatFits(.unspecified))
    }
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let (text, button) = measure(proposal.width, subviews)
        return CGSize(width: max(text.width, button?.width ?? 0), height: text.height + (button.map { Self.spacing + $0.height } ?? 0))
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let text = measure(proposal.width, subviews).text
        subviews[0].place(at: bounds.origin, proposal: .init(width: proposal.width, height: text.height))
        subviews[1].place(at: CGPoint(x: bounds.minX, y: bounds.minY + text.height + Self.spacing), proposal: .unspecified)
        subviews[2].place(at: bounds.origin, proposal: .unspecified)
    }
}

/// In a conversation the message's own menu already copies the link, and a second menu would hide it.
/// A list has no such menu, and the menu of a notice is not about the message it shows.
private struct NativeLinkCardMenu: ViewModifier {
    let destination: URL?
    let canCopy: () -> Bool
    func body(content: Content) -> some View {
        if let destination {
            content.contextMenu {
                Button("Copy link") {
                    guard canCopy() else { return }
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(destination.absoluteString, forType: .string)
                }
            }
        } else { content }
    }
}

struct NativeLinkPreviewCard: View {
    let post: ChatPost
    let item: ChatIndexedLinkPreview
    @ObservedObject var model: NativeChatPreviewModel
    var allowsHiding = true
    var showsCopyMenu = false
    @State private var image: NSImage?
    @State private var favicon: NSImage?
    /// What each picture was loaded for. A reconnect asks again only for a missing one.
    @State private var imageSource = ""
    @State private var faviconSource = ""
    @StateObject private var website = NativeMessageWebsiteOpening()
    @State private var video:ChatYouTubeVideo?
    @State private var playingRequested = false
    private func openWebsite(_ destination:URL) {
        guard !website.busy else { return }
        playingRequested = false
        website.begin(model:model,post:post,destination:destination,source:.card(item.index))
    }
    private func playVideo(_ destination:URL) {
        guard !website.busy else { return }
        playingRequested = true
        let target = $video
        website.begin(model:model,post:post,destination:destination,source:.card(item.index),open:{ checked in
            guard let parsed = ChatYouTubeVideo(url:checked) else { return false }
            model.pauseRecordings()
            target.wrappedValue = parsed;return true
        })
    }
    private var imageMetadataSize:CGSize? {
        item.preview.image_prop.map { CGSize(width:$0.width,height:$0.height) }
    }
    private var reservedImageSize:CGSize? {
        NativeLinkPreviewImageLayout.reservedSize(image:item.preview.image,metadata:imageMetadataSize)
    }
    var body: some View {
        if let destination = item.preview.url.flatMap(ChatMessageLinks.webURL) {
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    if let favicon {
                        Image(nsImage: favicon).resizable().scaledToFit().frame(width: 16, height: 16).accessibilityHidden(true)
                    } else {
                        Image(systemName: "globe").frame(width: 16, height: 16).foregroundColor(NativeChatColors.muted).accessibilityHidden(true)
                    }
                    Text(destination.host ?? "Website").font(.system(size: 11, weight: .semibold)).foregroundColor(NativeChatColors.muted)
                    Spacer()
                    if allowsHiding, post.creator_id == model.userID {
                        Button { Task { await model.hideLinkPreview(post, index: item.index) } } label: { Image(systemName: "xmark") }
                            .buttonStyle(.plain).font(.system(size: 10)).foregroundColor(NativeChatColors.muted)
                            .accessibilityLabel("Hide link preview").help("Hide this preview")
                            .disabled(!model.canChangeOwnMessage(post))
                    }
                }.padding(.horizontal, 14).padding(.top, 12).padding(.bottom, 8)
                Button {
                    openWebsite(destination)
                } label: {
                    VStack(alignment: .leading, spacing: 7) {
                        Text(item.preview.title?.isEmpty == false ? item.preview.title! : destination.absoluteString)
                            .font(.system(size: 14, weight: .semibold)).foregroundColor(NativeChatColors.text).lineLimit(2)
                        if let description = item.preview.description, !description.isEmpty {
                            Text(description).font(.system(size: 12)).foregroundColor(NativeChatColors.muted).lineLimit(3)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 14).padding(.bottom, 12)
                    .contentShape(Rectangle())
                }.buttonStyle(.plain).overlay(NativeLinkCursor()).help(destination.absoluteString)
                    .accessibilityLabel("Open website: " + (item.preview.title ?? destination.host ?? "Website"))
                    .background {
#if DEBUG
                        NativeMessageActionMarker(postID:post.id,kind:"link-open:"+String(item.index))
#endif
                    }
                if let image,let size = NativeLinkPreviewImageLayout.displaySize(image:item.preview.image,metadata:imageMetadataSize,loaded:image.size),
                   let renderedSize = NativeLinkPreviewImageLayout.renderedSize(loaded:image.size,slot:size) {
                    Button {
                        if ChatYouTubeVideo(url:destination) != nil { playVideo(destination) }
                        else { openWebsite(destination) }
                    } label: {
                        Image(nsImage: image).resizable().scaledToFit()
                            .frame(width:renderedSize.width,height:renderedSize.height)
                            .frame(width:size.width,height:size.height)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .overlay {
                                if ChatYouTubeVideo(url:destination) != nil {
                                    Image(systemName:"play.circle.fill").font(.system(size:44)).symbolRenderingMode(.palette)
                                        .foregroundStyle(.white,Color.black.opacity(0.7)).accessibilityHidden(true)
                                }
                            }
                            .contentShape(Rectangle())
                    }.buttonStyle(.plain).overlay(NativeLinkCursor()).padding(.horizontal, 14).padding(.bottom, 12)
                        .accessibilityLabel(ChatYouTubeVideo(url:destination) != nil ? "Play YouTube video" : "Open preview image website: " + (destination.host ?? "Website"))
                        .background {
#if DEBUG
                            NativeMessageActionMarker(postID:post.id,kind:"link-image:"+String(item.index))
#endif
                        }
                } else if let size = reservedImageSize {
                    // Keep geometry stable during the request and after a failed
                    // decode. This placeholder has no action or indefinite spinner.
                    Image(systemName:"photo").font(.system(size:min(24,min(size.width,size.height))))
                        .foregroundColor(NativeChatColors.muted)
                        .frame(width:size.width,height:size.height)
                        .background(NativeChatColors.canvas.opacity(0.5))
                        .clipped().frame(maxWidth:.infinity,alignment:.leading)
                        .padding(.horizontal,14).padding(.bottom,12).accessibilityHidden(true)
                }
                if ChatYouTubeVideo(url:destination) != nil {
                    HStack {
                        Button { playVideo(destination) } label: { Label("Play video",systemImage:"play.fill") }.buttonStyle(NativeToolbarButtonStyle())
                        Button("Open YouTube") { openWebsite(destination) }.buttonStyle(NativeToolbarButtonStyle())
                    }.padding(.horizontal,14).padding(.bottom,12).disabled(website.busy)
                }
                NativeMessageWebsiteFeedback(opening:website,model:model,confirmationAction:playingRequested ? "Play video" : "Open website").padding(.horizontal,14)
            }.frame(maxWidth: 400, alignment: .leading)
                .background(NativeChatColors.surface).clipShape(RoundedRectangle(cornerRadius: 9))
                .overlay(RoundedRectangle(cornerRadius: 9).stroke(NativeChatColors.separator))
                .modifier(NativeLinkCardMenu(destination: showsCopyMenu ? destination : nil) { model.canRead(post.channel_id) })
                .task(id: "\(model.linkPictureGeneration):\(post.id):\(item.index):\(model.accountGeneration):" + (item.preview.image ?? "")) {
                    let source = "\(post.id):\(item.index):\(model.accountGeneration):" + (item.preview.image ?? "")
                    if image != nil, imageSource == source { return }
                    image = nil; imageSource = source
                    let loaded = await model.linkPreviewImage(for: post, preview: item.preview)
                    if !Task.isCancelled { image = loaded }
                }
                .task(id: "\(model.linkPictureGeneration):\(post.id):\(item.index):\(model.accountGeneration):" + (item.preview.favicon ?? "")) {
                    let source = "\(post.id):\(item.index):\(model.accountGeneration):" + (item.preview.favicon ?? "")
                    if favicon != nil, faviconSource == source { return }
                    favicon = nil; faviconSource = source
                    let loaded = await model.linkPreviewFavicon(for: post, preview: item.preview)
                    if !Task.isCancelled { favicon = loaded }
                }
                .sheet(isPresented:Binding(get:{ video != nil },set:{ if !$0 { video = nil } })) {
                    if let video { NativeYouTubePlayerSheet(video:video) }
                }
                .onChange(of:model.accountGeneration) { _ in video = nil;website.clear() }
                .onChange(of:model.selection) { _ in video = nil;website.clear() }
                .onChange(of:model.connected) { if !$0 { video = nil;website.clear() } }
                .onChange(of:model.encryptionUnlocked) { _ in video = nil;website.clear() }
                .onChange(of:model.canRead(post.channel_id)) { if !$0 { video = nil;website.clear() } }
                .onChange(of:model.hidesLinkPreviews) { if $0 { video = nil;website.clear() } }
                .onChange(of:item.preview.url) { _ in video = nil;website.clear() }
                .onDisappear { image = nil; favicon = nil;website.clear();video = nil }
        }
    }
}
