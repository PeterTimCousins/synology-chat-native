import SwiftUI

struct NativeDisplayedReplyKey: PreferenceKey {
    static var defaultValue: ChatPost? { nil }
    static func reduce(value: inout ChatPost?, nextValue: () -> ChatPost?) {
        if let reply = nextValue() { value = reply }
    }
}

struct NativeReferencedMessage: View {
    @ObservedObject var model: NativeChatPreviewModel
    let notice: ChatPost
    let reference: ChatNoticeReference
    let account: Int
    @State private var fetched: ChatPost?
    @State private var unavailable = false
    @State private var failed = false
    @State private var retry = 0
    @State private var sourceVersion = 0

    @State private var opening: Task<Void, Never>?
    @State private var openFailure: String?

    private func openLabel(_ source: ChatPost) -> LocalizedStringKey {
        switch reference.kind {
        case .thread: return "Open thread"
        case .reply: return "Show reply in thread"
        case .poll: return "Show original poll"
        case .pin: return source.type == "vote" ? "Show original poll" : "Open pinned message"
        }
    }

    private var unavailableLabel: LocalizedStringKey {
        switch reference.kind {
        case .thread: return "This thread is no longer available."
        case .reply: return "This reply is no longer available."
        case .poll: return "This poll is no longer available."
        case .pin: return "This pinned message is no longer available."
        }
    }

    private struct LoadKey: Equatable {
        let revision: Int
        let loaded: Bool
        let retry: Int
    }

    var body: some View {
        let loaded = model.loadedNoticeTarget(reference)
        let source = (loaded ?? fetched).flatMap { model.canDisplayNoticeSource($0, reference: reference) ? $0 : nil }
        VStack(alignment: .leading, spacing: 6) {
            Text(notice.systemEventText(names: model.names, replyAuthorID: reference.kind == .reply && !unavailable ? source?.creator_id : nil))
                .foregroundColor(NativeChatColors.muted)
                .padding(.trailing, reference.kind == .reply ? 36 : 0)
            if !unavailable, let source {
                Button(openLabel(source)) {
                    open(source)
                }.buttonStyle(NativeLinkButtonStyle()).disabled(model.isEditingMessage || opening != nil)
                if let openFailure { Text(verbatim: openFailure).font(.callout).foregroundColor(NativeChatColors.warning) }
                if source.type == "vote" {
                    NativePollCard(post: source, model: model, embeddedInNotice: true) {
                        sourceVersion += 1
                        if (model.loadedNoticeTarget(reference) ?? fetched)?.isDeletedPoll != true {
                            fetched = nil
                            unavailable = true
                        }
                    }
                } else {
                    referencedContent(source)
                }
                NativeMessageSafetyNotice(post: source)
            } else if failed {
                Button(reference.kind == .poll ? "Retry loading poll" : "Retry loading message") { retry += 1 }.buttonStyle(NativeLinkButtonStyle())
            } else if unavailable || model.deletedPostIDs.contains(reference.postID) || reference.threadID.map(model.deletedPostIDs.contains) == true {
                Text(unavailableLabel)
                    .font(.callout).foregroundColor(NativeChatColors.muted)
            } else {
                ProgressView(reference.kind == .poll ? "Loading poll…" : "Loading message…").controlSize(.small)
            }
        }
        .preference(key: NativeDisplayedReplyKey.self, value: reference.kind == .reply && !unavailable ? source : nil)
        .task(id: LoadKey(revision: reference.kind != .poll && (loaded ?? fetched)?.type != "vote" ? 0 : model.pollRevision, loaded: loaded != nil, retry: retry)) {
            let version = sourceVersion
            do {
                let value = try await model.resolveNotice(notice, reference: reference)
                try Task.checkCancellation()
                guard sourceVersion == version else { return }
                fetched = loaded == nil ? value : nil
                unavailable = value == nil
                failed = false
            } catch {
                guard !Task.isCancelled, sourceVersion == version else { return }
                fetched = nil
                failed = model.canReadNotice(notice, reference: reference)
                unavailable = false
            }
        }
        .onReceive(model.collectionChanges) { change in
            guard change.accountGeneration == account, change.channelID == reference.channelID else { return }
            if change.postID != reference.postID {
                guard case .deleted = change.state, let parent = reference.threadID ?? fetched?.thread_id,
                      parent > 0, change.postID == parent else { return }
            }
            switch change.state {
            case .updated(let post):
                sourceVersion += 1
                fetched = model.canDisplayNoticeSource(post, reference: reference) ? post : nil
                openFailure = nil
                unavailable = fetched == nil
                failed = false
            case .deleted:
                sourceVersion += 1
                fetched = nil
                unavailable = true
                failed = false
            case .invalidated:
                break
            }
        }
        .onReceive(model.collectionResyncs) { current in
            if current == account { retry += 1 }
        }
        .onDisappear { opening?.cancel(); opening = nil }
    }

    private func open(_ source: ChatPost) {
        guard opening == nil else { return }
        openFailure = nil
        opening = Task { @MainActor in
            defer { opening = nil }
            do {
                try await model.openNoticeSource(source, notice: notice, reference: reference, account: account)
            } catch is CancellationError {} catch {
                guard !Task.isCancelled, model.canReadNotice(notice, reference: reference) else { return }
                openFailure = (error as? ChatTransferError)?.message ?? NativeLocalizedStrings.text(reference.kind == .pin ? "Could not open the pinned message. Try again." : "Could not open the thread. Try again.")
            }
        }
    }

    @ViewBuilder private func referencedContent(_ post: ChatPost) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if post.type == "file" {
                NativeMessageFileContent(post: post, model: model, openReferencedImage: {
                    model.openNoticeImage(post, notice: notice, reference: reference, account: account)
                })
            }
            if post.type == "sticker", let name = model.stickerName(post) {
                NativeStickerImage(assets: model.stickers, name: name, size: 160)
            } else if !post.message.isEmpty || post.type == "system" {
                NativeMessageText(post: post, model: model)
            }
            NativeBotAttachmentsView(post: post, model: model)
            ForEach(model.linkPreviews(for: post)) { preview in
                NativeLinkPreviewCard(post: post, item: preview, model: model, showsCopyMenu: true)
            }
        }
        .padding(.leading, 10)
        .overlay(alignment: .leading) { Rectangle().fill(NativeChatColors.separator).frame(width: 2) }
    }
}
