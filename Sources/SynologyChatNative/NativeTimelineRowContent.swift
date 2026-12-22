import SwiftUI

/// The same message, date divider and grouping composition in both timeline hosts.
struct NativeTimelineRowContent:View {
    let post:ChatPost
    let previous:ChatPost?
    @ObservedObject var model:NativeChatPreviewModel
#if DEBUG
    var fixtureEditor:NativeMessageEditorFixture? = nil
    var fixtureShowActions = false
#endif
    private var messageRow:NativeMessageRow {
        var row = NativeMessageRow(post:post,model:model,isContinuation:continuation)
#if DEBUG
        row.fixtureShowActions = fixtureShowActions
        if let fixtureEditor { return row.fixtureEditor(fixtureEditor) }
#endif
        return row
    }
    private var startsNewMessages:Bool { model.newMessagesPostID == post.id }
    private var startsDay:Bool { previous.map({ !Calendar.current.isDate($0.date,inSameDayAs:post.date) }) ?? true }
    private var continuation:Bool { !startsNewMessages && model.selectedChannel?.encrypted == false && NativeTimelineGrouping.isContinuation(post,after:previous,calendar:.current) }
    var body:some View {
        VStack(alignment:.leading,spacing:0) {
            if startsNewMessages {
                NativeTimelineNewMessagesDivider(date:startsDay ? model.dayLabel(post.date) : nil)
            } else if startsDay {
                NativeTimelineDayHeading(date:post.date,model:model)
            }
            messageRow
                .padding(.top,previous == nil || continuation ? 0 : 4)
                .id(post.id)
                .background(NativeTimelineRowMarker(postID:post.id,token:model.historyViewportToken).allowsHitTesting(false))
        }
    }
}
