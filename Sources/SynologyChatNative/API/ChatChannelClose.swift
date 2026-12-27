import Foundation

extension ChatChannel {
    var supportsClosing:Bool {
        id > 2 && ["private","public","anonymous"].contains(type) && is_joined == true && is_closed != true && (hide_global_at ?? 0) == 0
    }
    var archiveKind:ChatArchiveKind? { ChatArchiveKind(rawValue:type) }
}
/// The server archives messages when a channel closes. A channel without any gets no archive.
struct ChatHistoryArchived { let archive:ChatArchive? }
struct ChatChannelClosed { let archive:ChatArchive? }
struct ChatChannelClosePreparation {
    let channel:ChatChannel
    let priorArchiveIDs:Set<Int64>
    let accountGeneration:Int
}
