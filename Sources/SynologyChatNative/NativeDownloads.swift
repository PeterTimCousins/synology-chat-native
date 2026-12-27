import SwiftUI
import AppKit

@MainActor final class NativeDownloadDockIcon: NSImageView {
    private let progress = NSProgressIndicator()

    static func update(fraction: Double?, on tile: NSDockTile, icon: NSImage?) {
        guard let fraction else {
            if let view = tile.contentView as? NativeDownloadDockIcon {
                view.progress.stopAnimation(nil)
                tile.contentView = nil
                tile.display()
            }
            return
        }
        let view: NativeDownloadDockIcon
        if let current = tile.contentView as? NativeDownloadDockIcon {
            view = current
        } else {
            view = NativeDownloadDockIcon(frame: NSRect(origin: .zero, size: tile.size))
            view.image = icon
            view.imageScaling = .scaleProportionallyUpOrDown
            view.progress.style = .bar
            view.progress.minValue = 0
            view.progress.maxValue = 1
            view.progress.isDisplayedWhenStopped = true
            view.progress.controlSize = .regular
            view.addSubview(view.progress)
            tile.contentView = view
        }
        // With mixed known and unknown sizes the received bytes can exceed
        // the known total. The Dock uses an indeterminate bar in that case.
        view.progress.isIndeterminate = fraction > 1
        view.progress.doubleValue = min(1, fraction)
        if fraction > 1 { view.progress.startAnimation(nil) } else { view.progress.stopAnimation(nil) }
        view.layoutSubtreeIfNeeded()
        tile.display()
    }

    override func layout() {
        super.layout()
        let inset = bounds.width * 0.09
        progress.frame = NSRect(x: inset, y: bounds.height * 0.06,
                                width: max(0, bounds.width - 2 * inset), height: bounds.height * 0.13)
    }
}

struct NativeDownloadsView: View {
    @ObservedObject var model: NativeChatPreviewModel
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var clearAll = false
    @State private var epoch = -1
    private var records: [ChatDownloadRecord] { model.downloadHistory.filter { query.isEmpty || model.downloadName($0).matchesName(query) } }
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("Downloads").nativeDialogTitle(); Spacer()
                NativeRefreshButton(label: "Refresh files") { Task { await model.refreshDownloadFiles() } }.disabled(model.checkingDownloadFiles)
                NativeCloseButton { dismiss() }.keyboardShortcut(.cancelAction)
            }
            TextField("Find a download", text: $query).textFieldStyle(.nativeDialog)
            ScrollView {
                LazyVStack(spacing: 10) {
                    ForEach(records) { record in NativeDownloadRow(model: model, record: record) }
                    if records.isEmpty { Text(query.isEmpty ? "No downloads in this session" : "No matching downloads").foregroundColor(NativeChatColors.muted).frame(maxWidth: .infinity).padding(.vertical, 60) }
                }
            }.frame(height: 350)
            HStack {
                Button("Clear finished") { model.clearDownloadHistory() }.disabled(!model.downloadHistory.contains { !$0.state.active })
                if model.downloadHistory.contains(where: { $0.state.active }) { Button("Cancel all and clear…") { clearAll = true } }
                Spacer(); Button("Download settings…") { dismiss(); model.openSettings(.general) }
            }
            Text("History is kept for this account until sign-out or quitting. Clearing history leaves saved files in place.").font(.nativeDetail).foregroundColor(NativeChatColors.muted)
        }.padding(20).frame(width: 720).foregroundColor(NativeChatColors.text).background(NativeChatColors.canvas).nativeChatAppearance().tint(NativeChatColors.accent)
            .onAppear { epoch = model.accountGeneration; model.conversationLibraryVisible = true; Task { await model.refreshDownloadFiles() } }
            .onDisappear { model.conversationLibraryVisible = false }
            .onChange(of: model.accountGeneration) { if $0 != epoch { dismiss() } }
            .confirmationDialog("Cancel active downloads and clear this list?", isPresented: $clearAll, titleVisibility: .visible) {
                Button("Cancel downloads and clear history", role: .destructive) { model.clearDownloadHistory(cancelActive: true) }
                Button("Keep downloads", role: .cancel) { }
            } message: { Text("Downloads still running will stop. Saved files will stay on your Mac.") }
    }
}
struct NativeDownloadRow: View {
    @ObservedObject var model: NativeChatPreviewModel
    @ObservedObject var record: ChatDownloadRecord
    @ObservedObject private var opening: ChatSavedFileOpening
    init(model: NativeChatPreviewModel, record: ChatDownloadRecord) {
        self.model = model; self.record = record; self.opening = model.savedFileOpening
    }
    private var locked: Bool { model.downloadIsLocked(record) }
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Image(systemName: locked ? "lock" : record.state == .saved ? "doc" : "arrow.down.circle").foregroundColor(NativeChatColors.muted)
                Text(model.downloadName(record)).font(.nativeHeading).lineLimit(1).help(locked ? "Unlock the conversation to view this download" : record.filename)
                Spacer(); Text(verbatim: model.threadPostTime(record.startedAt)).font(.nativeDetail).foregroundColor(NativeChatColors.muted)
            }
            Text(record.progressLabel).font(.nativeDetail).foregroundColor(record.state == .failed ? NativeChatColors.warning : NativeChatColors.muted)
            if record.sourceRemoved {
                Text("The source attachment is no longer in the conversation.").font(.nativeDetail).foregroundColor(NativeChatColors.muted)
            }
            if record.state == .transferring { if let fraction = record.fraction { ProgressView(value: fraction) } else { ProgressView().progressViewStyle(.linear) } }
            if record.state == .saved, let failure = record.failure { Text(failure).foregroundColor(NativeChatColors.warning).font(.nativeDetail) }
            HStack {
                if record.state.active {
                    Button("Cancel download") { model.cancelDownload(postID: record.postID, matching: record.id) }
                }
                else {
                    if record.state == .saved {
                        Button("Open") { Task { await model.openDownload(record.id) } }.disabled(opening.busy || !model.canUseSavedDownload(record))
                        Button("Show in Folder") { Task { await model.openDownload(record.id, reveal: true) } }.disabled(!model.canUseSavedDownload(record))
                    }
                    Button(record.state == .saved || record.state == .replaced ? "Save another copy…" : record.state == .cancelled ? "Retry" : "Retry…") { Task { await model.retryDownload(record.id) } }.disabled(!model.canRetryDownload(record))
                }
                Spacer()
            }
        }.padding(14).background(NativeChatColors.surface).clipShape(RoundedRectangle(cornerRadius: 12))
    }
}
struct NativeDownloadSettingsView: View {
    @ObservedObject var preferences: ChatDownloadPreferences
    @State private var panel: NSOpenPanel?
    var body: some View {
        NativeSettingsSection("Downloads") {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Save files to").font(.nativeInterface)
                    Text(verbatim: folder).font(.nativeDetail).foregroundColor(NativeChatColors.muted).lineLimit(1).truncationMode(.middle).help(folder)
                }
                Spacer(minLength: 0)
                if preferences.usesOwnFolder { Button("Use Downloads") { preferences.reset() }.buttonStyle(NativeToolbarButtonStyle()).disabled(panel != nil) }
                Button("Change…") { choose() }.buttonStyle(NativeDialogButtonStyle()).disabled(panel != nil)
            }
            if preferences.usesOwnFolder, !preferences.ownFolderIsAvailable {
                NativeSettingsNote("This folder is not available now. Files are saved to Downloads until it is back.")
            }
            NativeSettingsSwitch("Ask where to save each file", isOn: $preferences.asksWhereToSave)
        }.onDisappear { panel?.cancel(nil) }
    }
    private var folder: String { (preferences.initialFolder?.path).map { NSString(string: $0).abbreviatingWithTildeInPath } ?? "Downloads" }
    private func choose() {
        let next = NSOpenPanel(); next.title = "Choose download folder"; next.prompt = "Use Folder"; next.canChooseDirectories = true; next.canChooseFiles = false
        next.allowsMultipleSelection = false; next.canCreateDirectories = true; next.directoryURL = preferences.initialFolder; panel = next
        next.begin { result in
            Task { @MainActor in if result == .OK, let url = next.url { preferences.chooseFolder(url) }; panel = nil }
        }
    }
}
