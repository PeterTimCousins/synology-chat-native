import SwiftUI

extension ChatWebhookSummary {
    /// It belongs to someone else and works in a conversation this account cannot see.
    func isPrivate(owner: Int64, isKnown: (Int64) -> Bool) -> Bool {
        guard creator_id != owner, kind?.usesChannel == true, let channel_id, channel_id != 0 else { return false }
        return !isKnown(channel_id)
    }

    /// One line on what the integration does. Nil when the server left out what that needs.
    /// Never add the callback address or token: either lets someone else use the integration.
    func purposeText(owner: Int64, channelTitle: (Int64) -> String?) -> String? {
        let unconfigured = NativeLocalizedStrings.text("Not set up yet")
        switch kind {
        case .incoming, .outgoing:
            if isPrivate(owner: owner, isKnown: { channelTitle($0) != nil }) { return NativeLocalizedStrings.text("Works in a private conversation") }
            guard let channel_id else { return nil }
            let title = channelTitle(channel_id) ?? NativeLocalizedStrings.text("a conversation that is no longer available")
            if kind == .incoming { return channel_id == 0 ? unconfigured : NativeLocalizedStrings.object("Posts to %@", title) }
            guard let word = about.triggerWord?.trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
            switch (channel_id, word.isEmpty) {
            case (0, true): return unconfigured
            case (0, false): return NativeLocalizedStrings.object("Forwards messages that start with “%@” in any public channel", word)
            case (_, true): return NativeLocalizedStrings.object("Forwards messages in %@", title)
            case (_, false): return NativeLocalizedStrings.objects("Forwards messages that start with “%@” in %@", word, title)
            }
        case .slash:
            guard let command = about.command else { return nil }
            guard !command.isEmpty else { return unconfigured }
            let usage = about.usage?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return NativeLocalizedStrings.object("Runs when someone enters %@", "/" + command + (usage.isEmpty ? "" : " " + usage))
        case .chatbot:
            if nickname.isEmpty { return unconfigured }
            return about.purpose.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
        case nil: return nil
        }
    }

    static func createdText(name: String?, date: String?) -> String? {
        switch (name, date) {
        case (let name?, let date?): return NativeLocalizedStrings.objects("Created by %@ on %@", name, date)
        case (let name?, nil): return NativeLocalizedStrings.object("Created by %@", name)
        case (nil, let date?): return NativeLocalizedStrings.object("Created on %@", date)
        case (nil, nil): return nil
        }
    }
}

extension ChatWebhookCatalogue {
    /// The official order: private ones last, then this account's own first, then the newest first.
    func listed(_ kind: ChatWebhookKind) -> [ChatWebhookSummary] {
        func rank(_ entry: ChatWebhookSummary) -> Int {
            entry.isPrivate(owner: ownerID, isKnown: { knownChannels[$0] != nil }) ? 2 : entry.creator_id == ownerID ? 0 : 1
        }
        return entries.filter { $0.kind == kind }.sorted {
            let first = rank($0), second = rank($1)
            return first == second ? $0.id > $1.id : first < second
        }
    }
}

/// One integration in the list. Someone else's is described but cannot be opened.
struct NativeWebhookRow: View {
    @ObservedObject var model: NativeChatPreviewModel
    let entry: ChatWebhookSummary
    let catalogue: ChatWebhookCatalogue
    let edit: () -> Void

    private var name: String { entry.nickname.isEmpty ? NativeLocalizedStrings.text("Unnamed integration") : entry.nickname }
    private var purpose: String? {
        entry.purposeText(owner: catalogue.ownerID) { id in catalogue.knownChannels[id].map(model.title) }
    }
    private var created: String? {
        ChatWebhookSummary.createdText(name: model.directoryUser(entry.creator_id).map(model.displayName),
                                       date: entry.about.createdAt.map { model.formattedDate($0, dateOnly: true) })
    }

    var body: some View {
        HStack(spacing: 12) {
            NativeUserAvatar(avatars: model.avatars, user: model.directoryUser(entry.id), name: name, size: 36)
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(verbatim: name).font(.nativeHeading).lineLimit(1)
                    Text(entry.is_disabled == true ? "Disabled" : "Enabled").font(.nativeDetail).foregroundColor(NativeChatColors.muted)
                }
                if let purpose { Text(verbatim: purpose).font(.nativeInterface).lineLimit(2).fixedSize(horizontal: false, vertical: true).help(purpose) }
                if let created { Text(verbatim: created).font(.nativeDetail).foregroundColor(NativeChatColors.muted).lineLimit(1) }
            }.accessibilityElement(children: .combine)
            Spacer(minLength: 0)
            if entry.editable(by: catalogue.ownerID) {
                Button("Edit…", action: edit).accessibilityLabel(Text(verbatim: NativeLocalizedStrings.object("Edit %@", name)))
            } else {
                Text("Managed by another account").font(.nativeDetail).foregroundColor(NativeChatColors.muted)
            }
        }.padding(12).background(NativeChatColors.surface).cornerRadius(8)
    }
}
