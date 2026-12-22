#if DEBUG
import AppKit
import SwiftUI
import XCTest
@testable import SynologyChatNative

@MainActor final class NativeTimelineActionFixtureTests:XCTestCase {
    private func model(actions:Bool = false) async throws -> NativeChatPreviewModel {
        let model = try await NativeTimelineChecks.makeModel(actions:actions)
        addTeardownBlock { @MainActor in NativeTimelineChecks.releaseHeldActionSet();model.signOutLocally() }
        return model
    }
    private func post(_ id:Int64,in model:NativeChatPreviewModel) throws -> ChatPost {
        try XCTUnwrap((model.posts+model.replies).first { $0.id == id })
    }
    private func count(_ key:String)->Int { NativeTimelineChecks.safeActionSnapshot()[key] as? Int ?? -1 }
    private func reactionOwned(_ post:ChatPost,name:String)->Bool {
        (post.reactions ?? []).contains { $0.sticker_name == name && $0.user_ids.contains(10) }
    }
    func testFileCaptionAppearsBelowTheAttachment() async throws {
        let model = try await model()
        let data = Data(#"""
        {"post_id":1003,"channel_id":23,"creator_id":10,"message":"Attachment caption","type":"file",
         "create_at":1000,"file_props":{"name":"Document.pdf","size":1234,"is_image":false}}
        """#.utf8)
        let post = try JSONDecoder().decode(ChatPost.self, from: data)
        let host = NSHostingView(rootView: NativeMessageRow(post: post, model: model))
        let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 640, height: 320),
                              styleMask: [], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.contentView = nil; window.close() }
        host.layoutSubtreeIfNeeded()

        func descendants(of view: NSView) -> [NSView] {
            view.subviews.flatMap { [$0] + descendants(of: $0) }
        }
        let views = descendants(of: host)
        // Selectable SwiftUI text was an NSTextField until macOS 27, which uses a private text view.
        let captions = views.filter {
            ($0 as? NSTextField)?.stringValue == post.message || $0.accessibilityValue() as? String == post.message
        }
        XCTAssertEqual(captions.count, 1)
        let caption = try XCTUnwrap(captions.first)
        let save = try XCTUnwrap(views.compactMap { $0 as? NativeMessageActionMarker.Marker }
            .first { $0.postID == post.id && $0.kind == "file-save" })
        XCTAssertLessThan(caption.convert(caption.bounds, to: nil).maxY, save.convert(save.bounds, to: nil).minY)
    }

    func testPhotoSaveAffordanceAppearsOnEntryAndClearsOnExitInAnInactiveReader() async throws {
        let model = try await model()
        let data = Data(#"""
        {"post_id":1003,"channel_id":23,"creator_id":10,"message":"","type":"file","create_at":1000,
         "file_props":{"name":"Photo.png","is_image":true,"image":{"width":160,"height":100}}}
        """#.utf8)
        let post = try JSONDecoder().decode(ChatPost.self, from: data)
        let photo = NativeMessagePhoto(post: post, model: model, openLabel: "Open image") {}
        let host = NSHostingView(rootView: photo.background(Color.white))
        let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 160, height: 100),
                              styleMask: [], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.contentView = nil; window.close() }
        host.layoutSubtreeIfNeeded()
        func trackingView(in view: NSView) -> NSView? {
            if view.trackingAreas.contains(where: {
                $0.owner === view && $0.options.contains([.activeAlways, .mouseEnteredAndExited, .inVisibleRect])
            }) { return view }
            return view.subviews.lazy.compactMap { trackingView(in: $0) }.first
        }
        let tracker = try XCTUnwrap(trackingView(in: host))
        XCTAssertNil(tracker.hitTest(NSPoint(x: 20, y: 20)))
        func brightness() throws -> CGFloat {
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let color = try XCTUnwrap(bitmap.colorAt(x: bitmap.pixelsWide / 2, y: bitmap.pixelsHigh / 10)?.usingColorSpace(.sRGB))
            return color.redComponent + color.greenComponent + color.blueComponent
        }
        let initial = try brightness()
        for entered in [true, false] {
            let event = try XCTUnwrap(NSEvent.enterExitEvent(with: entered ? .mouseEntered : .mouseExited,
                location: NSPoint(x: 80, y: 90), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: 1, trackingNumber: 0, userData: nil))
            if entered { tracker.mouseEntered(with: event) } else { tracker.mouseExited(with: event) }
            try await Task.sleep(nanoseconds: 50_000_000)
            host.layoutSubtreeIfNeeded()
            if entered { XCTAssertLessThan(try brightness(), initial - 0.05) }
            else { XCTAssertEqual(try brightness(), initial, accuracy: 0.02) }
        }
    }

    func testStandardConversationExposesOneChipPerNonemptyReactionGroup() async throws {
        let model = try await model()
        let data = Data(#"""
        {"post_id":1003,"channel_id":23,"creator_id":10,"message":"Reaction fixture","type":"normal","create_at":1000,
         "reactions":[{"sticker_name":"heart","user_ids":[10,10,0]},{"sticker_name":"heart","user_ids":[20]},
                      {"sticker_name":"eyes","user_ids":[]},{"sticker_name":"future_variant","user_ids":[30]}]}
        """#.utf8)
        let post = try JSONDecoder().decode(ChatPost.self,from:data)
        model.posts = [post]
        let conversation = NativeChatPreviewView(model: model, appearancePreferences: NativeAppearancePreferences(defaults: nil))
        let host = NSHostingView(rootView:conversation.environment(\.accessibilityEnabled, true))
        let window = NSWindow(contentRect:NSRect(x:-10000,y:-10000,width:860,height:640),styleMask:[],backing:.buffered,defer:false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.alphaValue = 0
        window.orderBack(nil)
        defer { window.contentView = nil; window.close() }
        func chips(in view: NSView) -> [NativeMessageActionMarker.Marker] {
            if let marker = view as? NativeMessageActionMarker.Marker, marker.kind.hasPrefix("reaction:") { return [marker] }
            return view.subviews.flatMap { chips(in:$0) }
        }
        for _ in 0..<8 {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(nanoseconds:10_000_000)
        }
        let markers = chips(in:host)
        XCTAssertEqual(markers.map(\.kind).sorted(),["reaction:future_variant","reaction:heart"])
        var elements: [AnyObject] = [host], seen = Set<ObjectIdentifier>()
        var participantActions: [String] = []
        while let element = elements.popLast() {
            guard seen.insert(ObjectIdentifier(element)).inserted else { continue }
            elements += (element.accessibilityChildren?() ?? []).map { $0 as AnyObject }
            if let actions = element.accessibilityCustomActions?(),
               let label = element.accessibilityLabel?() {
                participantActions += actions.filter { $0.name == "View reaction details" }.map { _ in label }
            }
        }
        XCTAssertEqual(participantActions, ["Heart, 2 reactions"])
        XCTAssertEqual(count("mutation_attempts"),0)
    }
    func testStandardTimelineExposesCurrentReplyCountAndRemovesEmptyShortcut() async throws {
        let model = try await model()
        func setCount(_ count: Int) throws {
            let data = Data(#"{"post_id":1003,"channel_id":23,"creator_id":10,"message":"Thread root","type":"normal","create_at":1000,"comment_count":\#(count)}"#.utf8)
            model.posts = [try JSONDecoder().decode(ChatPost.self, from: data)]
        }
        try setCount(1)
        let conversation = NativeChatPreviewView(model: model, appearancePreferences: .init(defaults: nil))
        let host = NSHostingView(rootView: conversation.environment(\.accessibilityEnabled, true))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 640), styleMask: [], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.alphaValue = 0
        window.orderBack(nil)
        defer { window.orderOut(nil); window.contentView = nil; window.close() }

        func shortcutLabels() async throws -> [String] {
            for _ in 0..<8 {
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            var labels: [String] = [], pending: [AnyObject] = [host], visited = Set<ObjectIdentifier>()
            while let element = pending.popLast() {
                guard visited.insert(ObjectIdentifier(element)).inserted else { continue }
                if element.accessibilityRole?() == .button, let label = element.accessibilityLabel?(),
                   label.hasPrefix("Open thread with ") { labels.append(label) }
                pending += (element.accessibilityChildren?() ?? []).map { $0 as AnyObject }
            }
            return labels
        }
        let singular = try await shortcutLabels()
        XCTAssertEqual(singular, ["Open thread with 1 reply"])
        try setCount(2)
        let plural = try await shortcutLabels()
        XCTAssertEqual(plural, ["Open thread with 2 replies"])
        try setCount(0)
        let empty = try await shortcutLabels()
        XCTAssertTrue(empty.isEmpty)
    }

    func testDefaultFixtureRemainsReadOnlyAndRejectsActualModelReaction() async throws {
        let model = try await model(),value = try post(1003,in:model)
        XCTAssertEqual(model.posts.count,7);XCTAssertEqual(NativeTimelineChecks.safeActionSnapshot()["actions_enabled"] as? Bool,false)
        await model.toggleReaction(value,kind:try XCTUnwrap(ChatReactionKind(rawValue:"heart")))
        XCTAssertEqual(count("set_count"),0);XCTAssertEqual(count("reaction_count"),0)
        XCTAssertGreaterThanOrEqual(count("mutation_attempts"),1);XCTAssertGreaterThanOrEqual(count("unknown_mutation_attempts"),1)
        XCTAssertFalse(reactionOwned(try post(1003,in:model),name:"heart"));XCTAssertNotNil(model.error)
    }
    func testEnabledFixtureAddsAndRemovesNonThumbReactionThroughCanonicalReadback() async throws {
        let model = try await model(actions:true),kind = try XCTUnwrap(ChatReactionKind(rawValue:"heart"))
        let draft = model.draft,threadDraft = model.threadDrafts[1003]
        XCTAssertFalse(reactionOwned(try post(1003,in:model),name:"heart"))
        await model.toggleReaction(try post(1003,in:model),kind:kind)
        XCTAssertTrue(reactionOwned(try post(1003,in:model),name:"heart"));XCTAssertNil(model.error)
        await model.toggleReaction(try post(1003,in:model),kind:kind)
        XCTAssertFalse(reactionOwned(try post(1003,in:model),name:"heart"));XCTAssertNil(model.error)
        XCTAssertEqual(count("reaction_count"),2);XCTAssertEqual(count("set_count"),0)
        XCTAssertEqual(NativeTimelineChecks.safeActionSnapshot()["reaction_post_ids"] as? [Int],[1003,1003])
        XCTAssertEqual(model.draft,draft);XCTAssertEqual(model.threadDrafts[1003],threadDraft)
    }
    func testEnabledFixtureOwnedEditPublishesExactBodyWithoutChangingComposerDraft() async throws {
        for id:Int64 in [1003,1008,1102] {
            let model = try await model(actions:true)
            if id == 1102 { await model.openThread(try post(1003,in:model)) }
            let original = try post(id,in:model),owner = UUID()
            let draft = model.draft,threadDraft = model.threadDrafts[1003],text = "Synthetic exact fixture edit e\u{301} 😀\nSecond line."
            model.beginMessageEditing(owner:owner,post:original)
            let session = try XCTUnwrap(model.messageEditorSession(owner:owner))
            let result = await model.edit(original,text:text,owner:owner,session:session)
            XCTAssertTrue(result);XCTAssertNil(model.error);XCTAssertEqual(count("set_count"),1)
            XCTAssertTrue(try post(id,in:model).message.utf8.elementsEqual(text.utf8))
            XCTAssertEqual(model.draft,draft);XCTAssertEqual(model.threadDrafts[1003],threadDraft);XCTAssertEqual(model.activeMessageEditor,owner)
            XCTAssertTrue(model.pendingMessageActions.isEmpty)
        }
    }
    func testHeldSaveIsPendingThenCommitsOnceWithoutPretendingToVerifyUIWorkingState() async throws {
        let model = try await model(actions:true),original = try post(1004,in:model),owner = UUID()
        model.beginMessageEditing(owner:owner,post:original)
        let session = try XCTUnwrap(model.messageEditorSession(owner:owner))
        NativeTimelineChecks.holdNextActionSet()
        let pending = Task { await model.edit(original,text:"Held synthetic edit",owner:owner,session:session) }
        for _ in 0..<100 {
            if NativeTimelineChecks.safeActionSnapshot()["holding_set"] as? Bool == true { break }
            try await Task.sleep(nanoseconds:5_000_000)
        }
        XCTAssertEqual(NativeTimelineChecks.safeActionSnapshot()["holding_set"] as? Bool,true)
        XCTAssertTrue(model.pendingMessageActions.contains(1004));XCTAssertEqual(count("set_count"),0)
        XCTAssertEqual(try post(1004,in:model).message,original.message)
        let duplicate = await model.edit(original,text:"Forbidden duplicate",owner:owner,session:session)
        XCTAssertFalse(duplicate)
        NativeTimelineChecks.releaseHeldActionSet();let result = await pending.value
        XCTAssertTrue(result);XCTAssertEqual(count("set_count"),1);XCTAssertTrue(model.pendingMessageActions.isEmpty)
        XCTAssertEqual(try post(1004,in:model).message,"Held synthetic edit")
    }
    func testSyntheticPNGDecodesAndOriginalViewerUsesStrictFakeFileResponse() async throws {
        let model = try await model(actions:true),imagePost = try post(1008,in:model)
        let thumbnail = await model.thumbnail(for:imagePost)
        XCTAssertEqual(thumbnail?.size,NSSize(width:96,height:64))
        model.openImage(imagePost)
        await model.imageHistoryTask?.value
        XCTAssertNil(model.imageHistoryError)
        XCTAssertEqual(model.imageViewerCount, 1)
        for _ in 0..<100 where model.imageViewerLoading { try await Task.sleep(nanoseconds:5_000_000) }
        XCTAssertNil(model.imageViewerError);XCTAssertEqual(model.imageViewerImage?.size,NSSize(width:96,height:64))
        model.viewOriginalImage()
        for _ in 0..<100 where model.imageViewerLoading { try await Task.sleep(nanoseconds:5_000_000) }
        XCTAssertTrue(model.imageViewerOriginal);XCTAssertNil(model.imageViewerError)
        XCTAssertEqual(model.imageViewerImage?.size,NSSize(width:96,height:64));XCTAssertFalse(model.imageViewerLoading)
        XCTAssertEqual(count("set_count"),0);XCTAssertEqual(count("reaction_count"),0)
        model.closeImageViewer()
    }
    func testDisablingActionsRestoresSevenCanonicalPostsAndExactDrafts() async throws {
        let model = try await model(actions:true),draft = model.draft,threadDrafts = model.threadDrafts
        XCTAssertEqual(model.posts.count,8)
        await NativeTimelineChecks.configureActions(model:model,enabled:false)
        XCTAssertEqual(model.posts.map(\.id),Array(Int64(1001)...1007))
        XCTAssertEqual(model.draft,draft);XCTAssertEqual(model.threadDrafts,threadDrafts)
        XCTAssertEqual(NativeTimelineChecks.safeActionSnapshot()["actions_enabled"] as? Bool,false)
        XCTAssertEqual(count("set_count"),0);XCTAssertEqual(count("reaction_count"),0)
    }
}
#endif
