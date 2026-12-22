import AppKit
import SwiftUI

/// Identifies the message body in a hosted row and connects reader keyboard
/// navigation to that row's current message actions.
struct NativeMessageBodyOrigin:NSViewRepresentable {
    let postID:Int64
    let displayedReply: ChatPost?
    var commands: (() -> NativeMessageCommands)? = nil
    func makeNSView(context:Context)->Marker { Marker() }
    func updateNSView(_ view:Marker,context:Context) {
        view.postID = postID
        view.displayedReply = displayedReply
        view.commands = context.environment.isEnabled ? commands : nil
    }
    static func dismantleNSView(_ view: Marker, coordinator: ()) {
        view.displayedReply = nil
        view.commands = nil
    }
    final class Marker:NSView {
        var postID:Int64 = 0
        var displayedReply: ChatPost?
        var commands: (() -> NativeMessageCommands)?
        override func hitTest(_ point:NSPoint)->NSView? { nil }
    }
}
