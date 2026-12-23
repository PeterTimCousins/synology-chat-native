import SwiftUI

extension NativeChatPreviewModel {
    /// Names what a renewal leaves out, so the choice is about real conversations, not IDs.
    func renewalOmissions(_ plan: ChatEncryptionManagement.Plan, inventory: ChatEncryptionManagement.Inventory) -> [ChatEncryptionRenewalReview.Omission] {
        plan.omittedChannelIDs.map { id in
            .init(kind: .conversation, id: id, name: channels.first { $0.id == id }.map(title) ?? channelNames[id] ?? "Conversation \(id)")
        } + plan.omittedArchiveIDs.map { id in
            guard let archive = inventory.archiveDetails[id] else { return .init(kind: .archive, id: id, name: "Archive \(id)") }
            return .init(kind: .archive, id: id, name: title(archive.props.channel) + " · " + archivePeriodPresentation(archive).label)
        }
    }
}

struct NativeRenewalOmissionsView: View {
    let omissions: [ChatEncryptionRenewalReview.Omission]
    @Binding var accepted: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Your current key cannot open these, so they will be left out", systemImage: "exclamationmark.triangle")
                .font(.nativeHeading).foregroundColor(NativeChatColors.warning).fixedSize(horizontal: false, vertical: true)
            if omissions.count > 5 { ScrollView { names }.frame(height: 130) } else { names }
            Text("They are locked now and will stay locked after renewal. Keep any older private.key file or password that may open them.")
                .font(.nativeInterface).foregroundColor(NativeChatColors.muted).fixedSize(horizontal: false, vertical: true)
            Toggle("Renew without these", isOn: $accepted)
                .accessibilityHint("Required before encryption keys can be renewed")
        }.padding(14).frame(maxWidth: .infinity, alignment: .leading)
            .background(NativeChatColors.surface).clipShape(RoundedRectangle(cornerRadius: 10))
    }
    private var names: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(omissions, id: \.self) { item in
                Label(item.name, systemImage: item.kind == .conversation ? "lock" : "archivebox")
                    .font(.nativeInterface).fixedSize(horizontal: false, vertical: true)
                    .accessibilityLabel((item.kind == .conversation ? "Conversation: " : "Archive: ") + item.name)
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}
