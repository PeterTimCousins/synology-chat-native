import SwiftUI

/// A local presentation of an existing post. The model retains all transfer,
/// preview, permission and failure handling; the card never opens a remote URL.
struct NativeFileAttachmentCard: View {
    let post: ChatPost
    @ObservedObject var model: NativeChatPreviewModel
    @State private var audioOwnerID = UUID()
    init(post: ChatPost, model: NativeChatPreviewModel, audioOwnerID: UUID = UUID()) {
        self.post = post; self.model = model
        _audioOwnerID = State(initialValue: audioOwnerID)
    }

    private var filename: String { model.attachmentName(post) }
    private var presentation: NativeFileAttachmentPresentation {
        .init(filename:filename,isImage:post.file_props?.is_image == true,size:post.file_props?.size,documentKind:model.documentKind(post))
    }
    private var saving: Bool { model.downloading.contains(post.id) }
    private var activeRecord: ChatDownloadRecord? {
        model.downloadHistory.first { $0.postID == post.id && $0.state.active }
    }

    var body: some View {
        VStack(alignment:.leading,spacing:10) {
            HStack(spacing:11) {
                HStack(spacing:11) {
                    Image(systemName:presentation.symbol)
                        .font(.system(size:20,weight:.medium)).foregroundColor(NativeChatColors.accent)
                        .frame(width:40,height:44).background(NativeChatColors.elevated)
                        .clipShape(RoundedRectangle(cornerRadius:8)).accessibilityHidden(true)
                    VStack(alignment:.leading,spacing:4) {
                        Text(filename).font(.system(size:13,weight:.semibold))
                            .lineLimit(1).truncationMode(.middle).help(filename)
                            .accessibilityLabel(filename)
                        Text(presentation.metadata).font(.caption).foregroundColor(NativeChatColors.muted)
                            .lineLimit(1).truncationMode(.tail)
                    }.frame(minWidth:0,maxWidth:.infinity,alignment:.leading)
                }.overlay { NativeFileDragSource(post:post,model:model,help:filename) }
                if saving {
                    Button { NativeCancelSaveClick.perform { model.cancelDownload(postID:post.id) } } label: { Image(systemName:"xmark") }
                        .buttonStyle(NativeToolbarButtonStyle())
                        .accessibilityLabel("Cancel download of " + filename).help("Cancel download")
                } else {
                    Button { Task { await model.saveAttachment(post) } } label: { Image(systemName:"arrow.down.to.line") }
                        .buttonStyle(NativeToolbarButtonStyle())
                        .accessibilityLabel("Save " + filename).help("Save attachment")
                        .disabled(!model.canStartSavingAttachment(post))
                        .background {
#if DEBUG
                            NativeMessageActionMarker(postID:post.id,kind:"file-save")
#endif
                        }
                }
            }
            if saving {
                if let record = activeRecord { NativeFileAttachmentTransferStatus(record:record) }
                else { Text("Preparing save…").font(.caption).foregroundColor(NativeChatColors.muted) }
            }
            if model.canPreviewDocument(post) {
                if let session = model.inlineRecording(postID: post.id, ownerID: audioOwnerID) {
                    inlineAudio(session)
                } else if model.documentKind(post) == .audio {
                    let source = model.recordingIdentity(for: post)
                    NativeAudioStartControls(progress: model.savedRecording(source)) { volume in
                        previewButton { model.openInlineAudio(post, ownerID: audioOwnerID, initialVolume: volume) }
                    }
                    .id(source)
                } else {
                    previewButton { model.openDocumentPreview(post, playMedia: true) }
                }
            }
        }
        .padding(12).frame(maxWidth:420,alignment:.leading)
        .background(NativeChatColors.surface)
        .clipShape(RoundedRectangle(cornerRadius:10))
        .overlay(RoundedRectangle(cornerRadius:10).strokeBorder(NativeChatColors.separator,lineWidth:1))
        .accessibilityElement(children:.contain)
        .accessibilityLabel("File attachment, " + filename)
        .onDisappear { model.closeInlineAudio(postID: post.id, ownerID: audioOwnerID) }
    }

    private func previewButton(action: @escaping () -> Void) -> some View {
        let isMedia = model.documentKind(post)?.isMedia == true
        return Button(action: action) {
            Label(isMedia ? "Play" : "Preview", systemImage: isMedia ? "play.fill" : "eye")
                .font(.system(size: 12, weight: .medium))
        }.buttonStyle(.plain).foregroundColor(NativeChatColors.accent)
            .accessibilityLabel((isMedia ? "Play " : "Preview ") + filename)
            .background {
#if DEBUG
                NativeMessageActionMarker(postID: post.id, kind: "file-preview")
#endif
            }
    }

    private func pendingVolume(_ session: NativeChatPreviewModel.DocumentSession) -> some View {
        NativeInlineAudioVolume(volume: Binding(get: { session.retryState.volume }, set: {
            model.setPendingAudioVolume($0, postID: post.id, ownerID: audioOwnerID)
        }))
    }

    @ViewBuilder private func inlineAudio(_ session: NativeChatPreviewModel.DocumentSession) -> some View {
        if session.loading {
            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                Text("Loading audio…").font(.callout).foregroundColor(NativeChatColors.muted)
                Spacer()
                pendingVolume(session)
                Button("Cancel") { model.retireDocument(session) }.buttonStyle(.plain)
            }.accessibilityElement(children: .contain)
        } else if let failure = session.error {
            VStack(alignment: .leading, spacing: 8) {
                Text(failure).font(.callout).foregroundColor(NativeChatColors.warning).fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button("Try again") { model.retryDocument(session) }
                    pendingVolume(session)
                    Button("Close") { model.retireDocument(session) }
                }.buttonStyle(.plain).foregroundColor(NativeChatColors.accent)
            }
        } else if case .media(let playback) = session.content {
            NativeInlineAudioControls(playback: playback, retry: { model.retryDocument(session) },
                                      expand: { model.expandInlineAudio(session) }, stop: { model.retireDocument(session) })
        }
    }
}

private struct NativeAudioStartControls<PlayButton: View>: View {
    let progress: NativeChatPreviewModel.RecordingProgress?
    @ViewBuilder let playButton: (NativeAudioVolume?) -> PlayButton
    @State private var selectedVolume: NativeAudioVolume?

    var body: some View {
        HStack(spacing: 12) {
            playButton(selectedVolume)
            if let progress, let duration = progress.duration, progress.state.position > 0 {
                Text("\(NativeMediaPlayback.timeLabel(progress.state.position)) / \(NativeMediaPlayback.timeLabel(duration))")
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .foregroundColor(NativeChatColors.muted)
            }
            NativeInlineAudioVolume(volume: Binding(get: { selectedVolume ?? progress?.state.volume ?? NativeAudioVolume() },
                                                   set: { selectedVolume = $0 }))
        }
    }
}

private struct NativeFileAttachmentTransferStatus: View {
    @ObservedObject var record: ChatDownloadRecord
    var body: some View {
        VStack(alignment:.leading,spacing:6) {
            Text(record.progressLabel).font(.caption).foregroundColor(NativeChatColors.muted)
                .lineLimit(2).fixedSize(horizontal:false,vertical:true)
            if record.state == .transferring {
                ProgressView(value:record.fraction).progressViewStyle(.linear)
                    .accessibilityLabel("Attachment download progress")
            }
        }
    }
}
