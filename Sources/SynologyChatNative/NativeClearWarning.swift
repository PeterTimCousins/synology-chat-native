import SwiftUI

/// The way out of a saved warning when checking it settles nothing. Clearing sends nothing.
struct NativeClearWarningButton: View {
    let clear: () throws -> Void
    @State private var asking = false
    @State private var failure: String?
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button("I checked the outcome; clear this warning…") { asking = true }
            if let failure { Text(failure).font(.nativeDetail).foregroundColor(NativeChatColors.warning).fixedSize(horizontal: false, vertical: true) }
        }.alert("Clear this warning?", isPresented: $asking) {
            Button("Cancel", role: .cancel) { }
            Button("Clear warning") { do { try clear(); failure = nil } catch { failure = error.localizedDescription } }
        } message: { Text("The earlier request may already have been carried out, so check the result first. Clearing the warning sends nothing. Trying again afterwards could repeat the earlier request.") }
    }
}

/// Conversation starts whose answer was lost.
struct NativePendingConversationStarts: View {
    @ObservedObject var model: NativeChatPreviewModel
    var checks = false
    @State private var checking = false
    @State private var failure: String?
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(checks ? "An earlier conversation start needs verification." : "An earlier conversation start needs verification. Refresh checks for it without sending another request.").fixedSize(horizontal: false, vertical: true)
            ForEach(model.pendingConversationStarts.values.sorted { $0.id < $1.id }) { intent in
                HStack(alignment: .top) {
                    Text(verbatim: model.peerNames(intent)).lineLimit(2)
                    Spacer()
                    if checks { Button("Check status") { check(intent) } }
                    NativeClearWarningButton { try model.acknowledgeConversationStart(intent) }
                }.disabled(checking || model.quickSwitcherBusy || model.channelManagementBusy)
            }
            if let failure { Text(failure).fixedSize(horizontal: false, vertical: true) }
        }.font(.nativeDetail).foregroundColor(NativeChatColors.warning)
    }
    private func check(_ intent: ChatConversationStartIntent) {
        checking = true; failure = nil
        Task { @MainActor in
            defer { checking = false }
            do {
                _ = try await model.loadQuickSwitcher()
                if model.pendingConversationStarts[intent.id] != nil { failure = NativeLocalizedStrings.text("The conversation was not found. Nothing was sent again.") }
            } catch is CancellationError { }
            catch { failure = error.localizedDescription }
        }
    }
}
