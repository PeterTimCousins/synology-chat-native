import SwiftUI

extension ChatPost {
    /// A deleted message or poll has nothing left to quote.
    func canExplainArchivedNotice(_ reference: ChatNoticeReference) -> Bool {
        reference.matches(self) && (delete_at ?? 0) == 0 && !isDeletedPoll
    }
}

/// An archived notice about a pinned message, reply, poll or thread, with the message it refers to quoted below.
struct NativeArchivedNotice: View {
    let notice: ChatPost
    let archive: ChatArchive
    @ObservedObject var model: NativeChatPreviewModel
    /// Messages already on screen are used before the server is asked.
    let loaded: [ChatPost]
    var canOpen = true
    var searchHashtag: ((String) -> Void)?
    let open: (ChatArchiveMatch) -> Void
    private struct LoadKey: Hashable { let postID: Int64; let epoch: Int; let account: Int; let loaded: Bool; let retry: Int }
    private enum Lookup { case found(ChatPost), missing, failed }
    @State private var lookup: (key: LoadKey, result: Lookup)?
    @State private var retry = 0

    var body: some View {
        let reference = model.canReadArchive(archive) ? notice.noticeReference : nil
        let onScreen = reference.flatMap { target in loaded.first { $0.id == target.postID && $0.channel_id == target.channelID } }
        let key = LoadKey(postID: notice.id, epoch: model.archiveContentEpoch, account: model.accountGeneration, loaded: onScreen != nil, retry: retry)
        let result = reference.flatMap { state(onScreen, $0, key) }
        VStack(alignment: .leading, spacing: 6) {
            Text(model.archiveMessageText(notice, archive: archive, replyAuthorID: reference?.kind == .reply ? source(result)?.creator_id : nil))
                .foregroundColor(NativeChatColors.muted)
            if let reference {
                switch result {
                case .found(let source): quote(source)
                case .missing: Text(unavailable(reference.kind)).font(.nativeInterface).foregroundColor(NativeChatColors.muted)
                case .failed:
                    Button(reference.kind == .poll ? "Retry loading poll" : "Retry loading message") { retry += 1 }.buttonStyle(NativeLinkButtonStyle())
                case nil: ProgressView(reference.kind == .poll ? "Loading poll…" : "Loading message…").controlSize(.small)
                }
            }
        }
        .task(id: key) {
            guard let reference, onScreen == nil, lookup?.key != key else { return }
            let result: Lookup
            do { result = try await model.archivedNoticeSource(reference, archive: archive).map(Lookup.found) ?? .missing }
            catch is CancellationError { return }
            catch { result = .failed }
            guard !Task.isCancelled, model.archiveContentEpoch == key.epoch, model.accountGeneration == key.account else { return }
            lookup = (key, result)
        }
    }

    private func state(_ onScreen: ChatPost?, _ reference: ChatNoticeReference, _ key: LoadKey) -> Lookup? {
        if let onScreen { return onScreen.canExplainArchivedNotice(reference) ? .found(onScreen) : .missing }
        return lookup.flatMap { $0.key == key ? $0.result : nil }
    }
    private func source(_ result: Lookup?) -> ChatPost? { if case .found(let post) = result { return post };return nil }

    private func unavailable(_ kind: ChatNoticeReference.Kind) -> LocalizedStringKey {
        switch kind {
        case .thread: return "This thread is no longer available."
        case .reply: return "This reply is no longer available."
        case .poll: return "This poll is no longer available."
        case .pin: return "This pinned message is no longer available."
        }
    }

    @ViewBuilder private func quote(_ source: ChatPost) -> some View {
        let show = { open(ChatArchiveMatch(archive: archive, post: source)) }
        Button("Show message", action: show).buttonStyle(NativeLinkButtonStyle()).disabled(!canOpen)
        VStack(alignment: .leading, spacing: 6) {
            NativeAuthorName(model: model, userID: source.displayAuthorID).font(.nativeHeading)
            if source.type == "system" { Text(model.archiveMessageText(source, archive: archive)).foregroundColor(NativeChatColors.muted) }
            else {
                NativeArchivedMessageContent(post: source, archive: archive, model: model, searchHashtag: searchHashtag)
                if model.canOpenArchiveAttachment(source, archive: archive) {
                    NativeArchivedPicture(post: source, archive: archive, model: model, open: show).disabled(!canOpen)
                    Label(model.archiveFilename(source, archive: archive), systemImage: source.file_props?.is_image == true ? "photo" : "doc").font(.nativeInterface)
                }
            }
        }
        .padding(.leading, 10)
        .overlay(alignment: .leading) { Rectangle().fill(NativeChatColors.separator).frame(width: 2) }
    }
}
