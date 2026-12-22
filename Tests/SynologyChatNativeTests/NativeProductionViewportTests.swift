import AppKit
import SwiftUI
import XCTest
@testable import SynologyChatNative

/// These cases deliberately compile without DEBUG or any fixture editor types.
/// No API client, account, credentials, visible window or external calls exist.
@MainActor final class NativeProductionViewportTests:XCTestCase {
    private struct Harness {
        let model:NativeChatPreviewModel
        let host:NSHostingView<AnyView>
        let window:NSWindow
        let scroll:NativeTimelineScrollView
        let document:NativeVirtualTimeline.Document
    }
    private func post(_ id:Int64,thread:Int64? = nil,text:String? = nil) throws -> ChatPost {
        var fields:[String:Any] = ["post_id":id,"channel_id":23,"creator_id":10,"type":"normal","create_at":1000+id,"message":text ?? "Synthetic production viewport row \(id)"]
        if let thread { fields["thread_id"] = thread }
        return try JSONDecoder().decode(ChatPost.self,from:JSONSerialization.data(withJSONObject:fields))
    }
    private func scrolls(_ view:NSView)->[NativeTimelineScrollView] {
        (view as? NativeTimelineScrollView).map { [$0] } ?? view.subviews.flatMap(scrolls)
    }
    private func settle(_ value:Harness) async throws {
        for _ in 0..<12 { try await Task.sleep(nanoseconds:15_000_000);value.host.layoutSubtreeIfNeeded() }
        XCTAssertFalse(value.window.isVisible)
    }
    private func make(thread:Bool) async throws -> Harness {
        _ = NSApplication.shared
        let model = NativeChatPreviewModel(restoreNotificationPreference:false,notificationDefaults:nil)
        model.channels = [try JSONDecoder().decode(ChatChannel.self,from:Data(#"{"channel_id":23,"name":"Synthetic release viewport","type":"channel","encrypted":false,"unread":0}"#.utf8))]
        model.selection = 23;model.connected = true;model.liveStatus = .live
        model.posts = try (500..<530).map { try post(Int64($0)) }
        model.draft = "Synthetic unsent main draft"
        let appearance = NativeAppearancePreferences(defaults:nil),content:AnyView
        if thread {
            model.threadRoot = try post(9000)
            model.replies = try (100..<190).map { try post(Int64($0),thread:9000) }
            model.replyDraft = "Synthetic unsent thread draft"
            content = AnyView(NativeThreadView(appearancePreferences:appearance,model:model).usingNativeMessageViewport())
        } else {
            content = AnyView(NativeChatPreviewView(model:model,appearancePreferences:appearance).usingNativeMessageViewport())
        }
        let host = NSHostingView(rootView:AnyView(content.environment(\.nativeChatStyle,ChatAppearanceStyle.dark).preferredColorScheme(.dark)))
        let window = NSWindow(contentRect:NSRect(x:-10000,y:-10000,width:thread ? 640 : 1100,height:640),styleMask:[],backing:.buffered,defer:false)
        window.isReleasedWhenClosed = false;window.contentView = host
        addTeardownBlock { @MainActor in model.signOutLocally();host.rootView = AnyView(EmptyView());window.contentView = nil;window.close() }
        var found:NativeTimelineScrollView?
        for _ in 0..<60 {
            try await Task.sleep(nanoseconds:15_000_000);host.layoutSubtreeIfNeeded()
            found = scrolls(host).first { $0.documentView is NativeVirtualTimeline.Document && $0.contentView.bounds.height > 0 }
            if found != nil { break }
        }
        let scroll = try XCTUnwrap(found),document = try XCTUnwrap(scroll.documentView as? NativeVirtualTimeline.Document)
        let result = Harness(model:model,host:host,window:window,scroll:scroll,document:document)
        try await settle(result);return result
    }
    private func readable(_ value:Harness)->(id:Int64,offset:CGFloat)? {
        let clip = value.scroll.documentVisibleRect
        for (index,row) in value.document.canonicalRows.enumerated() {
            guard case let .post(id) = row else { continue }
            let rect = value.document.rect(ofRow:index)
            if rect.intersection(clip).height >= min(20,rect.height),value.document.hostedView(forRow:index) != nil { return (id,rect.minY-clip.minY) }
        }
        return nil
    }
    private func assertBoundedOrder(_ value:Harness,file:StaticString = #filePath,line:UInt = #line) {
        let indexes = value.document.subviews.map { value.document.row(for:$0) }
        XCTAssertTrue(indexes.allSatisfy { $0 >= 0 },file:file,line:line)
        XCTAssertEqual(indexes,indexes.sorted(),file:file,line:line)
        XCTAssertLessThanOrEqual(indexes.count,32,file:file,line:line)
    }
    private func capture(_ value:Harness,name:String) throws {
        guard let path = ProcessInfo.processInfo.environment["NATIVE_PRODUCTION_VIEWPORT_EVIDENCE"] else { return }
        let directory = URL(fileURLWithPath:path,isDirectory:true)
        try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
        value.host.needsDisplay = true;value.host.displayIfNeeded()
        let bitmap = try XCTUnwrap(value.host.bitmapImageRepForCachingDisplay(in:value.host.bounds))
        value.host.cacheDisplay(in:value.host.bounds,to:bitmap)
        let bytes = try XCTUnwrap(bitmap.representation(using:.png,properties:[:]))
        try bytes.write(to:directory.appendingPathComponent(name+".png"),options:.withoutOverwriting)
    }
    private func bodyOrigin(_ id:Int64,in value:Harness) throws -> CGFloat {
        func markers(_ view:NSView)->[NativeMessageBodyOrigin.Marker] {
            (view as? NativeMessageBodyOrigin.Marker).map { [$0] } ?? view.subviews.flatMap(markers)
        }
        let index = try XCTUnwrap(value.document.canonicalRows.firstIndex(of:.post(id)))
        let cell = try XCTUnwrap(value.document.hostedView(forRow:index))
        let marker = try XCTUnwrap(markers(cell).first { $0.postID == id && $0.bounds.height > 0 })
        return marker.convert(marker.bounds,to:value.document).minY-value.scroll.documentVisibleRect.minY
    }
    private struct Swipe { var pageHeights:Set<Int> = [],strayed:CGFloat = 0,blank = 0,steps = 0,times:[Double] = [] }
    /// Moves the page up as a trackpad does, 40 points at a time, and lets each step's layout finish.
    private func swipeUp(_ value:Harness,steps:Int) async -> Swipe {
        var result = Swipe()
        for _ in 0..<steps {
            let clip = value.scroll.documentVisibleRect
            guard clip.minY > 40,let before = readable(value) else { break }
            result.pageHeights.insert(Int(value.document.bounds.height))
            let start = ProcessInfo.processInfo.systemUptime
            value.scroll.input?()
            value.scroll.contentView.scroll(to:NSPoint(x:0,y:clip.minY-40));value.scroll.reflectScrolledClipView(value.scroll.contentView)
            for index in value.document.canonicalRows.indices where value.document.rect(ofRow:index).intersects(value.scroll.documentVisibleRect) && value.document.hostedView(forRow:index) == nil { result.blank += 1 }
            for _ in 0..<3 { await withCheckedContinuation { next in DispatchQueue.main.async { next.resume() } } }
            value.host.layoutSubtreeIfNeeded()
            result.times.append((ProcessInfo.processInfo.systemUptime-start)*1000)
            if let index = value.document.canonicalRows.firstIndex(of:.post(before.id)) {
                result.strayed = max(result.strayed,abs(value.document.rect(ofRow:index).minY-value.scroll.documentVisibleRect.minY-before.offset-40))
            }
            result.steps += 1
        }
        return result
    }
    private func mixedText(_ id:Int64)->String {
        switch id % 6 {
        case 0:return "Short \(id)"
        case 1:return String(repeating:"A longer synthetic paragraph that wraps over several lines in the window. ",count:6)
        case 2:return "```\n"+(1...9).map { "let value\($0) = \(id)" }.joined(separator:"\n")+"\n```"
        case 3:return "> Quoted\n\nAnswer \(id)"
        case 4:return (1...14).map { "Line \($0)" }.joined(separator:"\n")
        default:return "One ordinary sentence for message \(id)."
        }
    }
    func testSwipingUpIsSteady() async throws {
        for thread in [false,true] {
            let value = try await make(thread:thread)
            let posts = try (500..<620).map { try post(Int64($0),thread:thread ? 9000 : nil,text:mixedText(Int64($0))) }
            if thread { value.model.replies = posts } else { value.model.posts = posts }
            for _ in 0..<4 {
                try await settle(value)
                value.scroll.contentView.scroll(to:NSPoint(x:0,y:value.document.bounds.height-value.scroll.documentVisibleRect.height));value.scroll.reflectScrolledClipView(value.scroll.contentView)
            }
            // The rest is measured once the reader has been still for a moment.
            var height:CGFloat = 0
            for _ in 0..<30 where height != value.document.bounds.height { height = value.document.bounds.height;try await settle(value);try await settle(value);try await settle(value) }
            let result = await swipeUp(value,steps:200),times = result.times.sorted(),name = thread ? "thread" : "conversation"
            print("SWIPE \(name) steps \(result.steps) lengths \(result.pageHeights.count) blank \(result.blank) median \(times[times.count/2]) p95 \(times[times.count*95/100]) max \(times.last ?? 0) ms")
            XCTAssertGreaterThan(result.steps,100,name)
            XCTAssertEqual(result.pageHeights.count,1,"The page and its scroll bar keep their length: "+name)
            XCTAssertEqual(result.blank,0,"No message is still missing when it comes into view: "+name)
            XCTAssertLessThan(result.strayed,1,name)
        }
    }
    /// Heights are measured in a view without a window. Loading pictures and previews starts when a row appears.
    func testMeasuringARowDoesNotMakeItAppear() async throws {
        var appeared = false,started = false
        let host = NSHostingView(rootView:AnyView(Text("Synthetic").onAppear { appeared = true }.task { started = true }.frame(width:400)))
        XCTAssertGreaterThan(host.fittingSize.height,0)
        try await Task.sleep(nanoseconds:100_000_000)
        XCTAssertFalse(appeared);XCTAssertFalse(started)
    }
    func testTheBounceAtBothEndsIsLeftToTheTrackpad() {
        func springs(_ y:CGFloat,target:CGFloat,height:CGFloat = 2000)->Bool {
            NativeVirtualTimeline.Coordinator.springsBack(clip:NSRect(x:0,y:y,width:600,height:500),height:height,target:target)
        }
        XCTAssertTrue(springs(-30,target:0));XCTAssertTrue(springs(1530,target:1500))
        XCTAssertFalse(springs(0,target:0));XCTAssertFalse(springs(700,target:640));XCTAssertFalse(springs(1500,target:1500))
        XCTAssertFalse(springs(-30,target:400),"A page arriving above still keeps the message in place")
        XCTAssertFalse(springs(1530,target:900),"So does a message above that turns out shorter")
        XCTAssertFalse(springs(-30,target:0,height:300))
    }
    func testFocusedDraftPagesItsReaderAndPreservesSelection() async throws {
        func editor(in view: NSView) -> NativeComposerText.ComposerTextView? {
            if let field = view as? NativeComposerText.ComposerTextView, field.isEditable { return field }
            return view.subviews.lazy.compactMap { editor(in: $0) }.first
        }
        for thread in [false, true] {
            let value = try await make(thread: thread)
            let field = try XCTUnwrap(editor(in: value.host))
            let draft = field.string
            XCTAssertTrue(value.window.makeFirstResponder(field))
            let selection = NSRange(location: 2, length: 4)
            field.setSelectedRange(selection)
            try await settle(value)
            let clip = value.scroll.contentView
            clip.scroll(to: .zero)
            value.scroll.reflectScrolledClipView(clip)
            try await settle(value)
            XCTAssertEqual(value.scroll.documentVisibleRect.minY, 0, accuracy: 1)
            XCTAssertGreaterThan(value.document.bounds.height, value.scroll.documentVisibleRect.height * 2)
            for (code, character) in [(UInt16(121), "\u{f72d}"), (UInt16(116), "\u{f72c}")] {
                let visible = value.scroll.documentVisibleRect
                let target = code == 121 ? visible.minY + visible.height : max(0, visible.minY - visible.height)
                let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero,
                    modifierFlags: .function, timestamp: 0, windowNumber: value.window.windowNumber,
                    context: nil, characters: character, charactersIgnoringModifiers: character,
                    isARepeat: false, keyCode: code))
                // AppKit handles document scrolling differently while dispatching a
                // queued page key. Dispatch it through the draft's actual window.
                NSApp.postEvent(event, atStart: true)
                let queued = try XCTUnwrap(NSApp.nextEvent(matching: .keyDown, until: Date(),
                                                           inMode: .default, dequeue: true))
                XCTAssertEqual(queued.windowNumber, value.window.windowNumber)
                value.window.sendEvent(queued)
                XCTAssertEqual(value.scroll.documentVisibleRect.minY, target, accuracy: 1)
                try await settle(value)
                XCTAssertTrue(value.window.firstResponder === field)
                XCTAssertEqual(field.selectedRange(), selection)
                XCTAssertEqual(field.string, draft)
                XCTAssertEqual(thread ? value.model.replyDraft : value.model.draft, draft)
            }
        }
    }

    func testBothReadersKeepTheSurvivingMessageBodyAfterHistoryReplacement() async throws {
        for thread in [false, true] {
            let value = try await make(thread: thread)
            let id: Int64 = thread ? 140 : 515
            let index = try XCTUnwrap(value.document.canonicalRows.firstIndex(of: .post(id)))
            value.scroll.contentView.scroll(to: NSPoint(x: 0, y: value.document.rect(ofRow: index).minY))
            value.scroll.reflectScrolledClipView(value.scroll.contentView)
            try await settle(value)
            let anchor = try XCTUnwrap(readable(value)).id
            let survivor = anchor + 1
            let before = try bodyOrigin(survivor, in: value)
            let mainDraft = value.model.draft, replyDraft = value.model.replyDraft
            if thread { value.model.replies.removeAll { (anchor - 7...anchor).contains($0.id) } }
            else { value.model.posts.removeAll { (anchor - 7...anchor).contains($0.id) } }
            try await settle(value)
            XCTAssertEqual(try bodyOrigin(survivor, in: value), before, accuracy: 1 / value.window.backingScaleFactor)
            XCTAssertEqual(value.model.draft, mainDraft)
            XCTAssertEqual(value.model.replyDraft, replyDraft)
            assertBoundedOrder(value)
            try capture(value, name: thread ? "surviving-thread" : "surviving-main")
        }
    }

    func testNativeReadersExposeDistinctAccessibilityLabels() async throws {
        let conversation = try await make(thread:false)
        let thread = try await make(thread:true)
        XCTAssertEqual(conversation.scroll.accessibilityLabel(), "Conversation messages")
        XCTAssertEqual(thread.scroll.accessibilityLabel(), "Thread replies")
    }

    func testMainPrependRetainsPayloadWhenFirstDayHeadingDisappears() async throws {
        let value = try await make(thread:false)
        value.model.canLoadOlder = true;try await settle(value)
        value.scroll.contentView.scroll(to:.zero);value.scroll.reflectScrolledClipView(value.scroll.contentView);try await settle(value)
        let before = try bodyOrigin(500,in:value),original = value.model.posts
        let fields:[String:Any] = ["post_id":499,"channel_id":23,"creator_id":20,"type":"normal","create_at":1499,"message":"Earlier synthetic message from another author"]
        let previous = try JSONDecoder().decode(ChatPost.self,from:JSONSerialization.data(withJSONObject:fields))
        value.model.posts = [previous]+original
        for delay:UInt64 in [100_000_000,100_000_000,800_000_000] {
            try await Task.sleep(nanoseconds:delay);value.host.layoutSubtreeIfNeeded()
            XCTAssertEqual(try bodyOrigin(500,in:value),before,accuracy:1/value.window.backingScaleFactor)
            assertBoundedOrder(value)
        }
        XCTAssertEqual(value.model.draft,"Synthetic unsent main draft")
    }
    func testThreadPrependRetainsPayloadWhenFirstReplyBecomesGrouped() async throws {
        let value = try await make(thread:true)
        value.model.canLoadOlderReplies = true;try await settle(value)
        let index = try XCTUnwrap(value.document.canonicalRows.firstIndex(of:.post(100)))
        value.scroll.contentView.scroll(to:NSPoint(x:0,y:value.document.rect(ofRow:index).minY));value.scroll.reflectScrolledClipView(value.scroll.contentView);try await settle(value)
        let before = try bodyOrigin(100,in:value),original = value.model.replies
        value.model.replies = [try post(99,thread:9000)]+original
        for delay:UInt64 in [100_000_000,100_000_000,800_000_000] {
            try await Task.sleep(nanoseconds:delay);value.host.layoutSubtreeIfNeeded()
            XCTAssertEqual(try bodyOrigin(100,in:value),before,accuracy:1/value.window.backingScaleFactor)
            assertBoundedOrder(value)
        }
        XCTAssertEqual(value.model.replyDraft,"Synthetic unsent thread draft")
    }
    func testStandardConversationMountsLoadedHistoryAtLatestOrItsRequestedMessage() async throws {
        try await checkLoadedHistory(inThread: false)
    }

    func testStandardThreadMountsLoadedHistoryAtLatestOrItsRequestedReply() async throws {
        try await checkLoadedHistory(inThread: true)
    }

    private func checkLoadedHistory(inThread: Bool) async throws {
        for target: Int64? in [nil, 520] {
            let model = NativeChatPreviewModel(restoreNotificationPreference: false, notificationDefaults: nil)
            model.channels = [try JSONDecoder().decode(ChatChannel.self, from: Data(#"{"channel_id":23,"name":"History","type":"channel","encrypted":false,"unread":0}"#.utf8))]
            model.selection = 23
            model.connected = true
            model.liveStatus = .live
            let appearance = NativeAppearancePreferences(defaults: nil)
            let content: AnyView
            if inThread {
                model.threadRoot = try post(300)
                model.replies = try (500..<560).map { try post(Int64($0), thread: 300) }
                model.replyDraft = "Unsent reply"
                model.threadViewingContext = target != nil
                model.nativeThreadScrollPostID = target
                content = AnyView(NativeThreadView(appearancePreferences: appearance, model: model))
            } else {
                model.posts = try (500..<560).map { try post(Int64($0)) }
                model.viewingMessageContext = target != nil
                model.scrollPostID = target
                content = AnyView(NativeChatPreviewView(model: model, appearancePreferences: appearance))
            }
            model.draft = "Unsent"
            let host = NSHostingView(rootView: content)
            let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 1024, height: 680),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            defer { window.contentView = nil; window.close(); model.signOutLocally() }
            func settle() async throws {
                for _ in 0..<24 { host.layoutSubtreeIfNeeded(); try await Task.sleep(nanoseconds: 20_000_000) }
            }
            func views<T: NSView>(_ parent: NSView, of type: T.Type) -> [T] {
                if let match = parent as? T { return [match] }
                return parent.subviews.flatMap { views($0, of: type) }
            }
            try await settle()
            let observer = try XCTUnwrap(views(host, of: NativeTimelineViewport.Observer.self).first)
            let scroll = try XCTUnwrap(observer.enclosingScrollView)
            let document = try XCTUnwrap(scroll.documentView)
            let expected = target ?? 559
            let marker = views(document, of: NativeTimelineRowMarker.Marker.self).first { $0.postID == expected }
            XCTAssertTrue(marker.map { $0.convert($0.bounds, to: document).intersects(scroll.documentVisibleRect) } == true)
            if target == nil {
                XCTAssertEqual(scroll.documentVisibleRect.maxY, document.bounds.maxY, accuracy: 1)
                let incoming = try post(560, thread: inThread ? 300 : nil,
                                        text: "First line\nSecond line\nThird line\nFourth line")
                if inThread { model.replies.append(incoming) } else { model.posts.append(incoming) }
                try await settle()
                XCTAssertEqual(scroll.documentVisibleRect.maxY, document.bounds.maxY, accuracy: 1,
                               "A reader at the bottom should follow the arriving message")
                scroll.contentView.scroll(to: .zero)
                scroll.reflectScrolledClipView(scroll.contentView)
                try await settle()
                if inThread { model.replies.append(try post(561, thread: 300)) }
                else { model.posts.append(try post(561)) }
                try await settle()
                XCTAssertEqual(scroll.documentVisibleRect.minY, 0, accuracy: 1, "Reading older messages must survive an incoming post")
            }
            XCTAssertEqual(model.draft, "Unsent")
            if inThread { XCTAssertEqual(model.replyDraft, "Unsent reply") }
        }
    }

    func testMainSelectorUsesNativeViewportWithoutDebugFixtures() async throws {
        let value = try await make(thread:false)
        XCTAssertEqual(value.document.canonicalRows.compactMap { if case let .post(id) = $0 { return id };return nil },Array(Int64(500)..<530))
        XCTAssertNotNil(readable(value));assertBoundedOrder(value)
        XCTAssertEqual(value.model.draft,"Synthetic unsent main draft")
        try capture(value,name:"main-viewport")
    }
    func testThreadSelectorRetainsOlderPixelThroughRealRowReflowWithoutDebugFixtures() async throws {
        let value = try await make(thread:true),token = value.model.nativeThreadViewportToken
        value.model.nativeThreadScrollPostID = 140;value.model.objectWillChange.send();try await settle(value)
        let index = try XCTUnwrap(value.document.canonicalRows.firstIndex(of:.post(140)))
        XCTAssertNotNil(value.document.hostedView(forRow:index))
        value.model.nativeThreadScrollPostID = nil;value.model.objectWillChange.send();try await settle(value)
        value.scroll.contentView.scroll(to:NSPoint(x:0,y:value.document.rect(ofRow:index).minY));value.scroll.reflectScrolledClipView(value.scroll.contentView)
        try await settle(value)
        let baseline = try XCTUnwrap(readable(value));XCTAssertEqual(baseline.id,140)
        let grown = try post(139,thread:9000,text:"Synthetic changed predecessor\n"+String(repeating:"Synthetic longer canonical line.\n",count:15))
        value.model.replies = try (100...190).filter { $0 != 143 }.map { id in id == 139 ? grown : try post(Int64(id),thread:9000) }
        for delay:UInt64 in [100_000_000,100_000_000,800_000_000] {
            try await Task.sleep(nanoseconds:delay);value.host.layoutSubtreeIfNeeded()
            let actual = try XCTUnwrap(readable(value))
            XCTAssertEqual(actual.id,baseline.id);XCTAssertEqual(actual.offset,baseline.offset,accuracy:1/value.window.backingScaleFactor)
            XCTAssertEqual(value.model.nativeThreadViewportToken,token);assertBoundedOrder(value)
        }
        XCTAssertEqual(value.model.replyDraft,"Synthetic unsent thread draft")
        XCTAssertEqual(value.model.posts.map(\.id),Array(Int64(500)..<530))
        XCTAssertEqual(value.model.replies.map(\.id),(100...190).filter { $0 != 143 }.map(Int64.init))
        try capture(value,name:"thread-reflow")
    }
    func testOptimizedViewportReleasesOffscreenHostsAcrossRepeatedReading() async throws {
        let value = try await make(thread:true),liveHosts = NSHashTable<NSView>.weakObjects()
        func recordHosts() {
            for child in value.document.subviews {
                if let host = (child as? NativeVirtualTimeline.Cell)?.host { liveHosts.add(host) }
            }
        }
        for id:Int64 in [100,120,140,160,180,140,110,160,120] {
            recordHosts()
            let index = try XCTUnwrap(value.document.canonicalRows.firstIndex(of:.post(id)))
            value.scroll.contentView.scroll(to:NSPoint(x:0,y:value.document.rect(ofRow:index).minY));value.scroll.reflectScrolledClipView(value.scroll.contentView)
            try await settle(value);recordHosts()
            XCTAssertNotNil(readable(value));assertBoundedOrder(value)
            XCTAssertGreaterThan(liveHosts.allObjects.count,0);XCTAssertLessThanOrEqual(liveHosts.allObjects.count,32)
        }
        XCTAssertEqual(value.model.replies.map(\.id),Array(Int64(100)..<190))
        XCTAssertEqual(value.model.replyDraft,"Synthetic unsent thread draft")
        try capture(value,name:"thread-recycled")
    }
    func testScrollingToEndOfContextReachesTheMeasuredPageBoundary() async throws {
        for thread in [false, true] {
            let value = try await make(thread: thread)
            let posts = try (200..<290).map { index in
                try post(Int64(index), thread: thread ? 9000 : nil, text: index >= 280
                    ? String(repeating: "A long line in an unmeasured message near the end.\n", count: 12)
                    : "Earlier message \(index)")
            }
            if thread {
                value.model.threadViewingContext = true
                value.model.replies = posts
                value.model.nativeThreadScrollPostID = 200
            } else {
                value.model.viewingMessageContext = true
                value.model.posts = posts
                value.model.scrollPostID = 200
            }
            try await settle(value)
            let last = try XCTUnwrap(value.document.canonicalRows.firstIndex(of: .post(289)))
            XCTAssertNil(value.document.hostedView(forRow: last))
            try XCTUnwrap(value.scroll.input)()
            let end = value.document.bounds.maxY - value.scroll.documentVisibleRect.height
            value.scroll.contentView.scroll(to: NSPoint(x: 0, y: end))
            value.scroll.reflectScrolledClipView(value.scroll.contentView)
            XCTAssertEqual(value.document.bounds.maxY, value.scroll.documentVisibleRect.maxY, accuracy: 1)
            try await settle(value)
            XCTAssertEqual(value.document.bounds.maxY, value.scroll.documentVisibleRect.maxY, accuracy: 1)
            XCTAssertNotNil(value.document.hostedView(forRow: last))
            assertBoundedOrder(value)
        }
    }

    func testConversationContextAtBottomKeepsItsVisibleMessageWhenLaterPostsAreAppended() async throws {
        let value = try await make(thread:false),token = value.model.historyViewportToken
        value.model.viewingMessageContext = true
        try await settle(value)
        // The user reached the page boundary after opening the context.
        try XCTUnwrap(value.scroll.input)()
        value.scroll.contentView.scroll(to:NSPoint(x:0,y:max(0,value.document.bounds.maxY-value.scroll.documentVisibleRect.height)))
        value.scroll.reflectScrolledClipView(value.scroll.contentView)
        try await settle(value)
        let baseline = try XCTUnwrap(readable(value))
        XCTAssertTrue(NativeScrollVisibility.isAtBottom(content:value.document.bounds,visible:value.scroll.documentVisibleRect,flipped:true))

        value.model.posts += try (530..<560).map { try post(Int64($0)) }
        for delay:UInt64 in [100_000_000,100_000_000,800_000_000] {
            try await Task.sleep(nanoseconds:delay)
            value.host.layoutSubtreeIfNeeded()
            let actual = try XCTUnwrap(readable(value))
            XCTAssertEqual(actual.id,baseline.id)
            XCTAssertEqual(actual.offset,baseline.offset,accuracy:1/value.window.backingScaleFactor)
            XCTAssertEqual(value.model.historyViewportToken,token)
            XCTAssertTrue(value.model.viewingMessageContext)
            assertBoundedOrder(value)
        }
        XCTAssertFalse(NativeScrollVisibility.isAtBottom(content:value.document.bounds,visible:value.scroll.documentVisibleRect,flipped:true))
        XCTAssertEqual(value.model.draft,"Synthetic unsent main draft")
    }
    func testThreadContextAtBottomKeepsItsVisibleReplyWhenLaterRepliesAreAppended() async throws {
        let value = try await make(thread:true),token = value.model.nativeThreadViewportToken
        value.model.threadViewingContext = true;value.model.canLoadNewerReplies = true;try await settle(value)
        XCTAssertTrue(value.document.canonicalRows.contains(.newer))
        value.scroll.contentView.scroll(to:NSPoint(x:0,y:max(0,value.document.bounds.maxY-value.scroll.documentVisibleRect.height)))
        value.scroll.reflectScrolledClipView(value.scroll.contentView);try await settle(value)
        let baseline = try XCTUnwrap(readable(value))
        XCTAssertTrue(NativeScrollVisibility.isAtBottom(content:value.document.bounds,visible:value.scroll.documentVisibleRect,flipped:true))
        value.model.replies += try (190..<220).map { try post(Int64($0),thread:9000) }
        for delay:UInt64 in [100_000_000,100_000_000,800_000_000] {
            try await Task.sleep(nanoseconds:delay);value.host.layoutSubtreeIfNeeded()
            let actual = try XCTUnwrap(readable(value))
            XCTAssertEqual(actual.id,baseline.id);XCTAssertEqual(actual.offset,baseline.offset,accuracy:1/value.window.backingScaleFactor)
            XCTAssertEqual(value.model.nativeThreadViewportToken,token);XCTAssertTrue(value.model.threadViewingContext)
            assertBoundedOrder(value)
        }
        XCTAssertFalse(NativeScrollVisibility.isAtBottom(content:value.document.bounds,visible:value.scroll.documentVisibleRect,flipped:true))
        XCTAssertEqual(value.model.replyDraft,"Synthetic unsent thread draft")
        try capture(value,name:"thread-forward-context")
    }
}
