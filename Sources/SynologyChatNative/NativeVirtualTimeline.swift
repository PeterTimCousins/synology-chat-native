import AppKit
import SwiftUI

/// Native viewport with one owner for document and hosted-row geometry.
@MainActor struct NativeVirtualTimeline:NSViewRepresentable {
    @ObservedObject var model:NativeChatPreviewModel
    var onBottomChanged:(Bool)->Void
    var paging: NativeTimelinePaging? = nil
#if DEBUG
    var fixtureEditors:[Int64:NativeMessageEditorFixture] = [:]
    var fixtureActionPosts:Set<Int64> = []
#endif
    var inThread = false
    var threadLatestRequest: UUID? = nil
#if DEBUG
    var traceViewportGeometry = false
#endif
    @Environment(\.nativeChatStyle) private var style
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.isEnabled) private var isEnabled
    /// A small data adapter keeps the geometry owner identical for both readers.
    @MainActor private struct Source {
        let model:NativeChatPreviewModel
        let inThread:Bool
        var loaded:[ChatPost] { model.timelinePosts(inThread: inThread) }
        var items:[ChatPost] {
            let posts = loaded
            return inThread ? posts.filter { $0.id != model.threadRoot?.id } : posts
        }
        var loading:Bool { inThread ? model.loadingThread : model.loadingHistory }
        var viewingContext:Bool { inThread ? model.threadViewingContext : model.pageEndsEarly }
        var target:Int64? { inThread ? model.nativeThreadScrollPostID : model.scrollPostID }
        var root:ChatPost? { inThread ? model.threadRoot : nil }
        var older:Bool { inThread ? model.canLoadOlderReplies : model.canLoadOlder }
        var newer:Bool { inThread ? model.threadViewingContext && model.canLoadNewerReplies : model.pageEndsEarly && model.canLoadNewer }
        var introduction:Bool { !inThread && model.isAtHistoryStart }
        var empty:Bool { inThread ? model.showsEmptyThread : items.isEmpty && !loading && model.error == nil && !model.pageEndsEarly }
        var scope:NativeTableTimelineState.Scope {
            .init(account:model.accountGeneration,channel:model.selection,
                  token:inThread ? model.nativeThreadViewportToken : model.historyViewportToken,rootID:root?.id)
        }
    }
    private var source:Source { Source(model:model,inThread:inThread) }
    func makeCoordinator()->Coordinator { Coordinator() }
    func makeNSView(context:Context)->NSScrollView { makeTimelineView(coordinator:context.coordinator) }
    func updateNSView(_ view:NSScrollView,context:Context) {
        if let scroll = view as? NativeTimelineScrollView {
            paging?.reader = scroll
            scroll.attachmentPaste.configure(model: model, inThread: inThread, enabled: isEnabled)
            scroll.attachmentPaste.attach(to: scroll)
        }
        context.coordinator.update(self)
    }
    /// The list fills the space it is given. Without this, every scroll step solves the layout of all its rows to find a size.
    func sizeThatFits(_ proposal:ProposedViewSize,nsView:NSScrollView,context:Context)->CGSize? {
        proposal.replacingUnspecifiedDimensions(by:.zero)
    }
    static func dismantleNSView(_ view:NSScrollView,coordinator:Coordinator) {
        (view as? NativeTimelineScrollView)?.attachmentPaste.attach(to: nil)
        coordinator.detach()
    }

    func makeTimelineView(coordinator:Coordinator)->NativeTimelineScrollView {
        let scroll = NativeTimelineScrollView(frame:.zero)
        scroll.drawsBackground = false;scroll.borderType = .noBorder
        scroll.hasVerticalScroller = true;scroll.autohidesScrollers = true
        scroll.identifier = .init("native-virtual-timeline")
        scroll.setAccessibilityLabel(inThread
            ? NativeLocalizedStrings.text("Thread replies")
            : NativeLocalizedStrings.text("Conversation messages"))
        // For VoiceOver only. As a tool tip it would appear wherever the pointer rests on the messages.
        scroll.setAccessibilityHelp(NativeLocalizedStrings.text("Press Return to choose a visible message, then Right Arrow for its actions."))
        let document = Document(frame:.zero);document.identifier = .init("native-virtual-timeline")
        scroll.documentView = document
        coordinator.attach(scroll:scroll,document:document);coordinator.update(self)
        return scroll
    }

    final class Document:NSView {
        override var isFlipped:Bool { true }
        override var acceptsFirstResponder:Bool { true }
        override func keyDown(with event:NSEvent) {
            if let scroll = enclosingScrollView as? NativeTimelineScrollView,scroll.handleNavigation(event) { return }
            super.keyDown(with:event)
        }
        private(set) var canonicalRows:[NativeTableTimelineState.Row] = []
        private var rectangles:[NSRect] = []
        fileprivate var containers:[NativeTableTimelineState.Row:Cell] = [:]
#if DEBUG
        fileprivate var diagnostics:(()->[String:Any])?
        var debugDiagnostics:[String:Any] { diagnostics?() ?? [:] }
#endif
        var numberOfRows:Int { canonicalRows.count }
        func rect(ofRow index:Int)->NSRect { rectangles.indices.contains(index) ? rectangles[index] : .zero }
        func row(for view:NSView)->Int {
            var current:NSView? = view
            while let node = current,node !== self {
                if let container = node as? Cell { return canonicalRows.firstIndex(of:container.identity) ?? -1 }
                current = node.superview
            }
            return -1
        }
        func hostedView(forRow index:Int)->NSView? {
            guard canonicalRows.indices.contains(index) else { return nil }
            return containers[canonicalRows[index]]
        }
        fileprivate func publish(rows:[NativeTableTimelineState.Row],heights:[CGFloat],width:CGFloat,viewportHeight:CGFloat) {
            var y:CGFloat = 0
            var frames:[NSRect] = [];frames.reserveCapacity(rows.count)
            for height in heights { frames.append(NSRect(x:0,y:y,width:width,height:height));y += height }
            canonicalRows = rows;rectangles = frames
            let size = NSSize(width:width,height:max(y,viewportHeight))
            if frame.size != size { setFrameSize(size) }
            for (row,container) in containers {
                if let index = rows.firstIndex(of:row) { if container.frame != frames[index] { container.frame = frames[index] } }
                // Only an open sheet still needs this row. It waits beside the page, where nobody sees it.
                else if container.frame.minX >= 0 { container.setFrameOrigin(NSPoint(x:-20000,y:0)) }
            }
        }
        fileprivate func intersecting(_ visible:NSRect)->[Int] {
            guard visible.minY.isFinite,visible.maxY.isFinite,visible.height > 0,!rectangles.isEmpty else { return [] }
            // Binary search the canonical prefix sums; no message hosts are
            // created to discover the viewport's row range.
            var low = 0,high = rectangles.count
            while low < high {
                let middle = (low+high)/2
                if rectangles[middle].maxY <= visible.minY { low = middle+1 } else { high = middle }
            }
            var result:[Int] = [],index = low
            while index < rectangles.count,rectangles[index].minY < visible.maxY {
                result.append(index);index += 1
            }
            return result
        }
    }
    final class Host:NSHostingView<AnyView> {
        var invalidated:(()->Void)?
        /// The message's menu, built once for each click. SwiftUI's own menu here is built again and again while it is
        /// open in a thread, which keeps the processor busy and uses more and more memory.
        var messageMenu:((NSEvent)->NSMenu?)?
        override func menu(for event:NSEvent)->NSMenu? { messageMenu?(event) ?? super.menu(for:event) }
        /// Selectable text has macOS's text menu, without Reply or Edit. It is kept for text the reader has selected.
        override func hitTest(_ point:NSPoint)->NSView? {
            let hit = super.hitTest(point)
            guard messageMenu != nil,let event = Self.clickEvent(),
                  event.type == .rightMouseDown || (event.type == .leftMouseDown && event.modifierFlags.contains(.control)),
                  let hit,Self.isTextWithoutSelection(hit) else { return hit }
            return self
        }
        static var clickEvent:()->NSEvent? = { NSApp.currentEvent }
        /// macOS shows selectable text with a text field, its editor or a view of its own.
        static func isTextWithoutSelection(_ view:NSView)->Bool {
            if let field = view as? NSTextField { return field.isSelectable && !field.isEditable && (field.currentEditor()?.selectedRange.length ?? 0) == 0 }
            if let text = view as? NSTextView { return !text.isEditable && text.selectedRange().length == 0 }
            guard !(view is NSControl),let text = view.validRequestor(forSendType:.string,returnType:nil) as? NSServicesMenuRequestor else { return false }
            let board = NSPasteboard.withUniqueName()
            defer { board.releaseGlobally() }
            _ = text.writeSelection?(to:board,types:[.string])
            return board.string(forType:.string)?.isEmpty != false
        }
        private var lastHeight:CGFloat?
        override func invalidateIntrinsicContentSize() { super.invalidateIntrinsicContentSize();invalidated?() }
        override func layout() {
            super.layout()
            let height = fittingSize.height,scale = max(1,window?.backingScaleFactor ?? 1)
            guard height.isFinite,height > 0 else { return }
            if lastHeight.map({ abs($0-height) >= 0.5/scale }) ?? true { lastHeight = height;invalidated?() }
        }
    }
    final class Cell:NSView {
        let identity:NativeTableTimelineState.Row
        var row:NativeTableTimelineState.Row? { identity }
        var host:NSHostingView<AnyView>?
        fileprivate var revision:Int?
        fileprivate var width:CGFloat = 0
        /// Set when the content may have a new height. Scrolling alone does not change one.
        fileprivate var needsMeasure = true
        fileprivate var editorHostEpoch = UUID()
        fileprivate var editorChange:NativeMessageEditorHostingChange?
#if DEBUG
        var debugEditorChange:NativeMessageEditorHostingChange? { editorChange }
#endif
        init(row:NativeTableTimelineState.Row) { self.identity = row;super.init(frame:.zero) }
        required init?(coder:NSCoder) { fatalError("init(coder:) is unavailable") }
        override var isFlipped:Bool { true }
        override func layout() { super.layout();if host?.frame != bounds { host?.frame = bounds } }
        fileprivate func clear() {
            editorHostEpoch = UUID();editorChange = nil
            (host as? Host)?.invalidated = nil;host?.removeFromSuperview();host = nil;removeFromSuperview()
        }
    }
    @MainActor final class Coordinator:NSObject {
        private weak var scroll:NativeTimelineScrollView?
        private weak var document:Document?
        private weak var activeMessageMenu: NSMenu?
        private var parent:NativeVirtualTimeline?
        private var state = NativeTableTimelineState()
        private var posts:[Int64:ChatPost] = [:]
        private var previous:[Int64:Int64] = [:]
        private var presentations:[Int64:Int] = [:]
        private var tokens:[NSObjectProtocol] = []
        private var queued = false,measuring = false,transaction = false
        private var lastClip:NSRect?
        private struct ReadingAnchor {
            let target:NativeTableTimelineState.Anchor
            let bodyOffset:Double?
            /// The first loaded message loses its date line and author once earlier ones are above it.
            var bottomOffset:Double? = nil
        }
        private var retainedAnchor:ReadingAnchor?
        private var pendingAnchor:ReadingAnchor?
        private var contextEndInput: NativeTableTimelineState.Ticket?
        private var navigation:Navigation?
        private var lastHistoryRevision:UUID?,lastLatestRevision:UUID?
        private var lastComposerEdit: UUID?
        private var lastThreadTarget:Int64?
        private var initial = true
        private var lastReportedBottom:Bool?
        /// The newest message already reported as read at the end.
        private var lastReportedNewest:Int64?
        /// The reader moved up by less than the allowance of the end, and stays there until something new arrives.
        private var heldNearEnd = false
        /// The rows on screen when a sheet opened over this list. The sheet, and what is typed in it, closes with
        /// the row it was opened from, so these rows stay until the sheet has closed.
        private var sheetRows:Set<NativeTableTimelineState.Row> = []
        /// The messages the last presentations were made from. An unchanged array keeps its storage.
        private var presentedItems:[ChatPost] = []
        private var reflections:[Int64:Int] = [:]
        private let autoload = NativeHistoryAutoload()
        /// Describes the rows on screen. The model can already have moved on to the page being installed.
        private var showsPartialPage = false
        private var viewportResizing = false
        private struct EditorLease {
            let row:NativeTableTimelineState.Row
            let owner:UUID
            let scope:NativeTableTimelineState.Scope
            let cellID:ObjectIdentifier
            let hostID:ObjectIdentifier
            let epoch:UUID
            var readingBeforeEdit:ReadingAnchor?
            var needsInitialReveal = true
            var takesKeyboard = false
        }
        private var editorLease:EditorLease?
        /// Heights are measured while nobody scrolls, so the page and its scroll bar keep their length during a swipe.
        private struct Premeasured { let height:Double,revision:Int,width:CGFloat }
        private var premeasured:[NativeTableTimelineState.Row:Premeasured] = [:]
        /// Rows near the viewport that are drawn before they are needed.
        private var ahead:Set<NativeTableTimelineState.Row> = []
        private var gesture = false,movesUp = true,preparing = false
        private var lastInput:TimeInterval = 0
#if DEBUG
        private var maxHosted = 0,heightCommits = 0
        private var viewportEvents:[[String:Any]] = []
        private let liveHosts = NSHashTable<Host>.weakObjects()
#endif
        private struct Navigation {
            let target:NativeTableTimelineState.Anchor
            let ticket:NativeTableTimelineState.Ticket
            let history:UUID,latest:UUID
            let centered:Bool
            var threadContext:Bool? = nil
            var reading:ReadingAnchor? = nil
        }
        func attach(scroll:NativeTimelineScrollView,document:Document) {
            self.scroll = scroll;self.document = document
            autoload.attach(to: scroll)
#if DEBUG
            document.diagnostics = { [weak self] in self?.diagnostics() ?? [:] }
#endif
            scroll.input = { [weak self] in self?.userScrolled() }
            scroll.chooseMessage = { [weak self] in self?.chooseVisibleMessage() ?? false }
            scroll.viewportResize = { [weak self] starting in self?.viewportResize(starting) }
            scroll.contentView.postsBoundsChangedNotifications = true
            tokens.append(NotificationCenter.default.addObserver(forName:NSView.boundsDidChangeNotification,object:scroll.contentView,queue:.main) { [weak self] _ in self?.boundsChanged() })
            // A sibling composer can change the clip's frame without a bounds
            // notification or a new timeline model value. Preserve its reader
            // through the same coalesced geometry path as ordinary resizing.
            for observed in [scroll,scroll.contentView] {
                observed.postsFrameChangedNotifications = true
                let event = observed === scroll ? "scroll-frame" : "clip-frame"
                tokens.append(NotificationCenter.default.addObserver(forName:NSView.frameDidChangeNotification,object:observed,queue:.main) { [weak self] _ in
                    self?.boundsChanged(event)
                })
            }
            for (name,moving) in [(NSScrollView.willStartLiveScrollNotification,true),(NSScrollView.didEndLiveScrollNotification,false)] {
                tokens.append(NotificationCenter.default.addObserver(forName:name,object:scroll,queue:.main) { [weak self] _ in
                    self?.gesture = moving
                    if !moving { self?.prepareRows() }
                })
            }
            tokens.append(NotificationCenter.default.addObserver(forName:NSWindow.didEndSheetNotification,object:nil,queue:.main) { [weak self] note in
                guard let self,let window = note.object as? NSWindow,window === self.scroll?.window,!self.sheetRows.isEmpty else { return }
                self.sheetRows = [];self.schedule()
            })
            for name in [NSScrollView.willStartLiveScrollNotification,NSScrollView.didLiveScrollNotification] {
                tokens.append(NotificationCenter.default.addObserver(forName:name,object:scroll,queue:.main) { [weak self] _ in self?.userScrolled() })
            }
        }
        func detach() {
            activeMessageMenu?.cancelTracking()
            tokens.forEach(NotificationCenter.default.removeObserver);tokens = []
            scroll?.input = nil;scroll?.viewportResize = nil;scroll?.chooseMessage = nil
            autoload.attach(to: nil)
#if DEBUG
            document?.diagnostics = nil
#endif
            editorLease = nil
            document?.containers.values.forEach { $0.clear() };document?.containers = [:]
            parent = nil;navigation = nil;pendingAnchor = nil;viewportResizing = false
            gesture = false;ahead = [];premeasured = [:]
            sheetRows = [];presentedItems = [];reflections = [:]
        }
        func update(_ value:NativeVirtualTimeline) {
            guard let scroll,let document else { return }
            let source = value.source,scope = source.scope,items = source.items
            let replaced = state.scope != scope
            // Capture the published document snapshot, never the model's new
            // indexes before their geometry has been committed.
            let resized = lastClip.map { $0.size != scroll.documentVisibleRect.size } ?? false
            // A new message is followed from anywhere near the end, as before a small step up.
            if items.last?.id != state.rows.last(where:{ if case .post = $0 { return true };return false })?.messageID { heldNearEnd = false }
            let anchor = replaced ? nil : (resized ? resizeAnchor() : captureAnchor())
            if source.viewingContext, !showsPartialPage {
                // The page stopped being the latest one, so its end is no longer a place to follow.
                navigation = nil
                if pendingAnchor?.target == .bottom { pendingAnchor = nil }
            }
            showsPartialPage = source.viewingContext
            let oldRows = state.rows,oldScope = state.scope
            let themeChanged = parent?.style != value.style || parent?.colorScheme != value.colorScheme
            parent = value
            // Describing a message is slow, and typing in the message box updates this list for every character.
            let sameItems = !replaced && Self.sameStorage(presentedItems,source.loaded)
            if !sameItems {
                presentedItems = source.loaded
                posts = Dictionary(items.map { ($0.id,$0) },uniquingKeysWith:{ _,last in last })
                previous = [:];reflections = [:]
                for (index,post) in items.enumerated() {
                    if index > 0 { previous[post.id] = items[index-1].id }
                    reflections[post.id] = String(reflecting:post).hashValue
                }
            }
            if !sameItems || value.inThread {
                presentations = [:]
                for (index,post) in items.enumerated() {
                    var hash = Hasher();hash.combine(reflections[post.id]);hash.combine(previous[post.id].flatMap { reflections[$0] })
                    if value.inThread { hash.combine(value.model.threadExcerptLines(for: post)) }
                    if value.inThread,index == 0 { hash.combine(source.root.map { String(reflecting:$0) }) }
                    presentations[post.id] = hash.finalize()
                }
            }
            if let root = source.root {
                var hash = Hasher();hash.combine(String(reflecting:root));hash.combine(value.model.threadExcerptLines(for: root));presentations[root.id] = hash.finalize()
            }
            let previousGeneration = state.generation
            state.replace(scope:scope,postIDs:items.map(\.id),older:source.older,
                          newer:source.newer,empty:source.empty,presentations:presentations,
                          threadRootID:source.root?.id,threadLatest:value.inThread && source.viewingContext,
                          introduction:source.introduction)
            if let menu = activeMessageMenu,
               previousGeneration != state.generation || !value.isEnabled || !value.model.connected || value.model.isEditingMessage || scope.channel.map(value.model.canRead) != true {
                menu.cancelTracking()
            }
            if replaced {
                editorLease = nil
                viewportResizing = false
#if DEBUG
                viewportEvents = []
#endif
                noteSheet()
                // A long absence or a failed refresh can load the same conversation again under an open sheet.
                if let oldScope,oldScope.account != scope.account || oldScope.channel != scope.channel || oldScope.rootID != scope.rootID { sheetRows = [] }
                for (row,container) in document.containers {
                    if keepsForSheet(row) { container.revision = nil }
                    else { container.clear();document.containers[row] = nil }
                }
                heldNearEnd = false;lastReportedNewest = nil
                ahead = [];premeasured = [:];movesUp = true
                // Do not expose a previous account's canonical ID map while
                // the replacement reader is waiting for its first layout.
                transaction = true
                document.publish(rows:[],heights:[],width:max(1,scroll.contentSize.width),viewportHeight:max(0,scroll.contentSize.height))
                transaction = false;lastClip = scroll.documentVisibleRect
                pendingAnchor = nil;retainedAnchor = nil;navigation = nil;initial = true;lastReportedBottom = nil
                lastHistoryRevision = nil;lastLatestRevision = nil;lastThreadTarget = nil
            } else { pendingAnchor = pendingAnchor ?? anchor }
            if themeChanged { document.containers.values.forEach { $0.revision = nil };premeasured = [:] }
            document.containers.values.forEach { $0.needsMeasure = true }
            if value.inThread,!replaced,oldRows != state.rows { navigation = nil }
            // Everything new already fits, so later messages follow at the bottom as usual.
            if !value.inThread,!replaced,!source.viewingContext,lastReportedBottom == true,oldRows != state.rows { navigation = nil }
            if let ticket = state.ticket, !source.loading, let edit = value.model.editRequest(inThread: value.inThread),
               edit.id != lastComposerEdit, state.index(of: edit.postID) != nil {
                navigation = Navigation(target: .post(edit.postID, offset: 0), ticket: ticket,
                    history: value.inThread ? scope.token : value.model.historyScrollRevision,
                    latest: value.inThread ? scope.token : value.model.latestHistoryScrollRevision,
                    centered: true, threadContext: value.inThread ? source.viewingContext : nil)
                lastComposerEdit = edit.id
                initial = false
            } else if let ticket = state.ticket,!source.loading,value.inThread {
                if let id = source.target,id != lastThreadTarget,state.index(of:id) != nil {
                    navigation = Navigation(target:.post(id,offset:0),ticket:ticket,history:scope.token,latest:scope.token,centered:true,threadContext:source.viewingContext)
                    initial = false;lastThreadTarget = id
                } else if initial && source.target == nil || value.threadLatestRequest != lastLatestRevision,!source.viewingContext,source.root != nil {
                    navigation = Navigation(target:.bottom,ticket:ticket,history:scope.token,latest:scope.token,centered:false,threadContext:source.viewingContext)
                    initial = false
                }
            } else if let ticket = state.ticket,!value.model.loadingHistory,!value.inThread {
                if value.model.historyScrollRevision != lastHistoryRevision,let id = value.model.scrollPostID,state.index(of:id) != nil {
                    let retained = value.model.scrollAnchorAtTop && oldRows != state.rows && oldRows.contains(.post(id)) ? anchor : nil
                    navigation = Navigation(target:retained?.target ?? .post(id,offset:value.model.openedAtUnread ? Double(NativeTimelineNewMessagesDivider.openingInset) : 0),ticket:ticket,history:value.model.historyScrollRevision,latest:value.model.latestHistoryScrollRevision,centered:!value.model.scrollAnchorAtTop,reading:retained)
                    initial = false;lastHistoryRevision = value.model.historyScrollRevision
                } else if value.model.latestHistoryScrollRevision != lastLatestRevision && !value.model.pageEndsEarly && !posts.isEmpty {
                    navigation = Navigation(target:.bottom,ticket:ticket,history:value.model.historyScrollRevision,latest:value.model.latestHistoryScrollRevision,centered:false);initial = false
                } else if initial && !posts.isEmpty && value.model.scrollPostID == nil && !value.model.pageEndsEarly {
                    navigation = Navigation(target:.bottom,ticket:ticket,history:value.model.historyScrollRevision,latest:value.model.latestHistoryScrollRevision,centered:false);initial = false
                }
            } else if let ticket = state.ticket, !value.inThread, value.model.pagingHistory, !value.model.pageEndsEarly, !posts.isEmpty,
                      value.model.latestHistoryScrollRevision != lastLatestRevision {
                // The latest message is already here, so it does not wait for an earlier page to arrive.
                navigation = Navigation(target:.bottom,ticket:ticket,history:value.model.historyScrollRevision,latest:value.model.latestHistoryScrollRevision,centered:false);initial = false
                lastLatestRevision = value.model.latestHistoryScrollRevision
            }
            // A request made during a load is still followed once the rows are in.
            if value.inThread { if !source.loading { lastLatestRevision = value.threadLatestRequest } }
            else if !value.model.loadingHistory { lastLatestRevision = value.model.latestHistoryScrollRevision }
            schedule()
        }
        private func current()->Bool {
            guard let parent,let document,let scroll,scroll.documentView === document else { return false }
            return state.scope == parent.source.scope
        }
        private func boundsChanged(_ event:String = "clip-bounds") {
#if DEBUG
            traceViewport(event)
#endif
            guard !transaction,let scroll else { return }
            let clip = scroll.documentVisibleRect
            if viewportResizing { lastClip = clip;return }
            if lastClip.map({ $0.size != clip.size }) == true { pendingAnchor = pendingAnchor ?? resizeAnchor() }
            else if let lastClip, lastClip.origin != clip.origin {
                autoload.moved(from: lastClip, to: clip, flipped: true)
                movesUp = clip.minY < lastClip.minY
                adoptUserPosition()
            }
            lastClip = clip;schedule()
        }
        private func viewportResize(_ starting:Bool) {
            // Releasing ownership is cleanup even if the originating reader
            // became stale during the native size setter.
            if !starting { viewportResizing = false }
            guard current() else { return }
            if starting {
                if !transaction { pendingAnchor = pendingAnchor ?? resizeAnchor() }
                viewportResizing = true
#if DEBUG
                traceViewport("resize-begin")
#endif
            } else {
                viewportResizing = false
#if DEBUG
                traceViewport("resize-end")
#endif
                lastClip = scroll?.documentVisibleRect;schedule()
            }
        }
        private func adoptUserPosition() {
            guard !transaction,current() else { return }
            state.userInput();navigation = nil;pendingAnchor = nil
            // Follow the end through row measurement only for the page the user scrolled.
            // A subsequent page append, width change or user movement invalidates the ticket.
            if parent?.source.viewingContext == true, let document, let clip = scroll?.documentVisibleRect,
               document.bounds.height > clip.height,
               abs(document.bounds.maxY - clip.maxY) <= 1 / max(1, document.window?.backingScaleFactor ?? 1) {
                contextEndInput = state.ticket
            } else {
                contextEndInput = nil
            }
            if let document,let clip = scroll?.documentVisibleRect {
                let short = document.bounds.maxY-clip.maxY,up = lastClip.map { clip.minY < $0.minY } ?? false
                heldNearEnd = (heldNearEnd || up) && short > 1/max(1,document.window?.backingScaleFactor ?? 1)
                    && NativeScrollVisibility.isAtBottom(content:document.bounds,visible:clip,flipped:true)
            }
            retainedAnchor = captureAnchor();lastClip = scroll?.documentVisibleRect;schedule()
        }
        /// A resize keeps the end in view for a reader who is near it.
        private func resizeAnchor()->ReadingAnchor? {
            heldNearEnd ? ReadingAnchor(target:.bottom,bodyOffset:nil) : retainedAnchor ?? captureAnchor()
        }
        private static func sameStorage(_ old:[ChatPost],_ new:[ChatPost])->Bool {
            old.count == new.count && old.withUnsafeBufferPointer { first in new.withUnsafeBufferPointer { first.baseAddress == $0.baseAddress } }
        }
        /// Which row opened the sheet cannot be seen from here, so every row drawn at that moment is kept.
        private func noteSheet() {
            guard let document,scroll?.window?.attachedSheet != nil else { sheetRows = [];return }
            if sheetRows.isEmpty { sheetRows = Set(document.containers.keys) }
        }
        private func keepsForSheet(_ row:NativeTableTimelineState.Row)->Bool {
            guard sheetRows.contains(row),let model = parent?.model,let channel = state.scope?.channel,model.canRead(channel) else { return false }
            // What was opened from a deleted message closes with it, unless somebody has work in it.
            guard let id = row.messageID,model.deletedPostIDs.contains(id) else { return true }
            return !model.unfinishedEditors.isEmpty
        }
        private func userScrolled() {
            lastInput = ProcessInfo.processInfo.systemUptime
            editorLease?.readingBeforeEdit = nil
            editorLease?.needsInitialReveal = false
            // A page shown before its refresh ends already belongs to the reader who scrolls it.
            if let parent,!parent.inThread,!posts.isEmpty { initial = false;lastLatestRevision = parent.model.latestHistoryScrollRevision }
            adoptUserPosition()
        }
        private func bodyMarker(postID:Int64,in container:Cell)->NativeMessageBodyOrigin.Marker? {
            func find(_ view:NSView)->NativeMessageBodyOrigin.Marker? {
                if let marker = view as? NativeMessageBodyOrigin.Marker,marker.postID == postID,marker.bounds.height > 0 { return marker }
                for child in view.subviews { if let marker = find(child) { return marker } }
                return nil
            }
            return container.host.flatMap(find)
        }
        private func bodyRect(postID:Int64,in container:Cell)->NSRect? {
            guard let document, let marker = bodyMarker(postID:postID,in:container) else { return nil }
            let rect = marker.convert(marker.bounds,to:document)
            return rect.minY.isFinite && rect.height.isFinite && rect.height > 0 ? rect : nil
        }
        private func chooseVisibleMessage() -> Bool {
            guard let scroll, let menu = visibleMessageMenu() else { return false }
            activeMessageMenu = menu
            defer { activeMessageMenu = nil }
            menu.popUp(positioning: nil, at: NSPoint(x: scroll.bounds.minX + 16, y: scroll.bounds.midY), in: scroll)
            return true
        }

        func visibleMessageMenu() -> NSMenu? {
            guard current(), let parent, parent.isEnabled, let document, let scroll, let scope = state.scope,
                  let channel = scope.channel, parent.model.connected, parent.model.canRead(channel),
                  !parent.model.isEditingMessage else { return nil }
            let menu = NSMenu(title: NativeLocalizedStrings.text("Choose a message"))
            for index in document.intersecting(scroll.documentVisibleRect) {
                let row = document.canonicalRows[index]
                let post: ChatPost?
                switch row {
                case .post(let id): post = posts[id]
                case .threadRoot: post = parent.source.root
                default: continue
                }
                guard let post, post.channel_id == channel, let cell = document.containers[row],
                      let marker = bodyMarker(postID: post.id, in: cell), let commands = marker.commands?() else { continue }
                let item = menu.addItem(withTitle: messageMenuTitle(post, displayedReply: marker.displayedReply, model: parent.model), action: nil, keyEquivalent: "")
                let postID = post.id, revision = presentations[postID]
                item.submenu = commands.keyboardMenu { [weak self, weak marker] in
                    guard let self, let marker, let document = self.document, let current = self.parent,
                          self.current(), self.state.scope == scope, self.presentations[postID] == revision,
                          current.isEnabled, current.model.connected, current.model.canRead(channel), !current.model.isEditingMessage,
                          marker.postID == postID, marker.window != nil, marker.isDescendant(of: document) else { return nil }
                    // AppKit can dispatch the menu item after a model change but before SwiftUI updates the row.
                    let source = current.source
                    let latest = source.root?.id == postID ? source.root : source.items.first { $0.id == postID }
                    guard let latest, String(reflecting: latest) == String(reflecting: post) else { return nil }
                    return marker.commands?()
                }
            }
            return menu.items.isEmpty ? nil : menu
        }

        /// The menu of the message under the pointer. A day heading above the message has none.
        private func messageMenu(in container:Cell,at point:NSPoint)->NSMenu? {
            func covers(_ view:NSView)->Bool {
                if view is NativeMessageHoverTracking.TrackingView { return view.bounds.contains(view.convert(point,from:nil)) }
                return view.subviews.contains(where:covers)
            }
            let postID:Int64
            switch container.identity { case let .post(id),let .threadRoot(id): postID = id;default: return nil }
            guard current(),let scope = state.scope,covers(container),let marker = bodyMarker(postID:postID,in:container),
                  let commands = marker.commands?() else { return nil }
            return commands.keyboardMenu { [weak self,weak marker] in
                // A new reaction may arrive while the menu is open, but the message must still be there.
                guard let self,let marker,self.current(),self.state.scope == scope,let source = self.parent?.source,
                      source.root?.id == postID || source.items.contains(where:{ $0.id == postID }),
                      marker.postID == postID,marker.window != nil else { return nil }
                return marker.commands?()
            }
        }

        private func messageMenuTitle(_ post: ChatPost, displayedReply: ChatPost?, model: NativeChatPreviewModel) -> String {
            if post.isReplyNotice {
                var parts = [NativeLocalizedStrings.text("Thread reply"), model.formattedDate(post.date, timeOnly: true)]
                if let reference = post.noticeReference, model.canReadNotice(post, reference: reference),
                   let reply = displayedReply, model.canDisplayNoticeSource(reply, reference: reference) {
                    parts.append(messageMenuExcerpt(reply, model: model))
                }
                return parts.filter { !$0.isEmpty }.joined(separator: " · ")
            }
            let name = model.authorLabel(post.displayAuthorID)
            let excerpt = messageMenuExcerpt(post, model: model)
            return [name, model.formattedDate(post.date, timeOnly: true), excerpt].filter { !$0.isEmpty }.joined(separator: " · ")
        }

        private func messageMenuExcerpt(_ post: ChatPost, model: NativeChatPreviewModel) -> String {
            if post.hasDeletedSource(in: model.deletedPostIDs) { return NativeLocalizedStrings.text("Message deleted") }
            if post.type == "sticker", let name = model.stickerName(post) {
                return model.stickers.sticker(name)?.displayName ?? name
            }
            let message = NativeMessageCommands.excerpt(model.messageText(post), mentions: model.mentionNames)
            if !message.isEmpty { return message }
            if post.type == "file" { return model.attachmentName(post) }
            for card in model.botAttachments(for: post) {
                let text = NativeMessageCommands.excerpt(card.text, mentions: model.mentionNames)
                if !text.isEmpty { return text }
                for action in card.actions {
                    let title = NativeMessageCommands.plainExcerpt(action.text)
                    if !title.isEmpty { return title }
                }
            }
            return ""
        }
        private func captureAnchor()->ReadingAnchor? {
            guard let document,let scroll else { return nil }
            let clip = scroll.documentVisibleRect
            guard clip.minY.isFinite,clip.height.isFinite,clip.height > 0 else { return nil }
            // Keep the visible message when more history may be appended.
            if !showsPartialPage, parent?.source.viewingContext != true, !heldNearEnd,
               NativeScrollVisibility.isAtBottom(content:document.bounds,visible:clip,flipped:true) {
                return ReadingAnchor(target:.bottom,bodyOffset:nil)
            }
            return visibleAnchor(in: document, clip: clip) { _ in true }
        }

        private func visibleAnchor(in document: Document, clip: NSRect, including: (Int64) -> Bool) -> ReadingAnchor? {
            let candidates = document.intersecting(clip).filter { index in
                let rect = document.rect(ofRow: index)
                return document.canonicalRows[index].messageID.map(including) == true && rect.intersection(clip).height >= min(20, rect.height)
            }
            // A row that has just come into view still has an estimated height. Holding on to it
            // would move the messages that are being read once its real height is known.
            guard let index = candidates.first(where: { state.heights[document.canonicalRows[$0]] != nil }) ?? candidates.first,
                  let id = document.canonicalRows[index].messageID else { return nil }
            let rect = document.rect(ofRow: index)
            let body = document.containers[document.canonicalRows[index]].flatMap { bodyRect(postID:id,in:$0) }
            return ReadingAnchor(target:.post(id,offset:Double(rect.minY-clip.minY)),bodyOffset:body.map { Double($0.minY-clip.minY) },
                                 bottomOffset: parent?.inThread == false && previous[id] == nil ? Double(rect.maxY - clip.minY) : nil)
        }
        /// Resolve deletions against the displayed geometry before publishing the
        /// replacement rows. Their absolute document offsets can differ by many pages.
        private func survivingAnchor(_ reading: ReadingAnchor?, in document: Document, clip: NSRect) -> ReadingAnchor? {
            guard let reading, case let .post(id, _) = reading.target else { return reading }
            let rootID = state.scope?.rootID
            func survives(_ id: Int64) -> Bool { posts[id] != nil || id == rootID }
            guard !survives(id) else { return reading }
            if let visible = visibleAnchor(in: document, clip: clip, including: survives) { return visible }

            // The whole viewport disappeared. Continue with the next surviving
            // message in the old reading order, or the preceding one at the end.
            let rows = document.canonicalRows
            guard let old = rows.firstIndex(where: { $0.messageID == id }) else { return nil }
            let next = rows.suffix(from: old + 1).lazy.compactMap(\.messageID).first(where: survives)
                ?? rows.prefix(old).reversed().lazy.compactMap(\.messageID).first(where: survives)
            return next.map { ReadingAnchor(target: .post($0, offset: 0), bodyOffset: nil) }
        }

        private func schedule() {
            guard !queued else { return };queued = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return };self.queued = false;self.commitGeometry()
            }
        }
        private func valid(_ request:Navigation)->Bool {
            guard let parent,current(),!parent.source.loading || (request.target == .bottom && !parent.inThread && parent.model.pagingHistory) else { return false }
            if case let .post(id,_) = request.target,state.index(of:id) == nil { return false }
            guard request.ticket.scope == state.scope,request.ticket.input == state.inputGeneration else { return false }
            if parent.inThread { return request.threadContext == parent.source.viewingContext && request.history == parent.source.scope.token }
            return request.threadContext == nil && request.history == parent.model.historyScrollRevision && request.latest == parent.model.latestHistoryScrollRevision
        }
        private func publish(width:CGFloat) {
            guard let document,let scroll else { return }
            document.publish(rows:state.rows,heights:state.rows.map { CGFloat(state.height(of:$0)) },width:width,viewportHeight:max(0,scroll.contentSize.height))
        }
        private func restore(_ anchor:NativeTableTimelineState.Anchor,centered:Bool) {
            guard let document,let scroll else { return }
            let clip = scroll.documentVisibleRect
            var target = anchor
            if centered,case let .post(id,_) = anchor,let index = state.index(of:id) {
                target = .post(id,offset:Double((clip.height-document.rect(ofRow:index).height)/2))
            }
            let origins = document.canonicalRows.indices.map { Double(document.rect(ofRow:$0).minY) }
            guard let y = NativeTableTimelineState.target(for:target,rows:document.canonicalRows,origins:origins,viewport:Double(clip.height),document:Double(document.bounds.height)) else { return }
            if gesture,!centered,navigation == nil,Self.springsBack(clip:clip,height:document.bounds.height,target:CGFloat(y)) { return }
            if anchor == .bottom { heldNearEnd = false }
            scroll.contentView.scroll(to:NSPoint(x:0,y:CGFloat(y)));scroll.reflectScrolledClipView(scroll.contentView)
        }
        /// A trackpad can pull the page past either end for a moment. macOS brings it back smoothly by itself.
        static func springsBack(clip:NSRect,height:CGFloat,target:CGFloat)->Bool {
            guard height > clip.height else { return false }
            return clip.minY < 0 && target <= 0 || clip.maxY > height && target >= height-clip.height
        }
        private func restoreReading(_ reading:ReadingAnchor) {
            guard let document else { return }
            if case let .post(id, _) = reading.target, let bottom = reading.bottomOffset, previous[id] != nil,
               let index = document.canonicalRows.firstIndex(of: .post(id)) {
                restore(.post(id, offset: bottom - Double(document.rect(ofRow: index).height)), centered: false)
            } else if case let .post(id,_) = reading.target,let offset = reading.bodyOffset,
               let index = document.canonicalRows.firstIndex(of:.post(id)) ?? document.canonicalRows.firstIndex(of:.threadRoot(id)),
               let cell = document.containers[document.canonicalRows[index]],let body = bodyRect(postID:id,in:cell) {
                let inset = Double(body.minY-document.rect(ofRow:index).minY)
                restore(.post(id,offset:offset-inset),centered:false)
            } else { restore(reading.target,centered:false) }
        }
        private func restoreNavigation(_ request:Navigation) {
            if let reading = request.reading,!request.centered { restoreReading(reading) }
            else { restore(request.target,centered:request.centered) }
        }
        private func commitGeometry() {
            guard !measuring,current(),let scroll,let document else { return }
            let width = scroll.contentSize.width,scale = max(1,document.window?.backingScaleFactor ?? 1)
            guard width.isFinite,width > 0,scroll.contentSize.height.isFinite,scroll.contentSize.height > 0 else { return }
            let reading = pendingAnchor ?? captureAnchor();pendingAnchor = nil
            measuring = true;transaction = true
            defer { measuring = false;transaction = false }
            _ = state.setWidth(Double(width),scale:Double(scale))
            guard let ticket = state.ticket else { return }
            let followsContextEnd = contextEndInput == ticket && navigation == nil && parent?.source.viewingContext == true
            let anchor = followsContextEnd ? ReadingAnchor(target: .bottom, bodyOffset: nil)
                : survivingAnchor(reading, in: document, clip: scroll.documentVisibleRect)
#if DEBUG
            traceViewport("commit-begin",anchor:anchor)
#endif
            publish(width:width)
            if let request = navigation,valid(request) { restoreNavigation(request) }
            else { navigation = nil;if let anchor { restoreReading(anchor) } }
            reconcile(width:width)
            var changed = false
            // Snapshot only the hosted window. Measurement may invalidate a
            // host, but cannot mutate this dictionary while it is enumerated.
            for (row,container) in Array(document.containers) {
                guard current(),state.accepts(ticket),document.containers[row] === container,let host = container.host else { continue }
                guard container.needsMeasure || state.heights[row] == nil else { continue }
                container.needsMeasure = false
                container.layoutSubtreeIfNeeded();host.layoutSubtreeIfNeeded()
                changed = state.commit(height:Double(host.fittingSize.height),for:row,ticket:ticket,scale:Double(scale)) || changed
            }
            if changed {
#if DEBUG
                heightCommits += 1
#endif
                publish(width:width)
            }
            // Apply published cell sizes to their hosts before reading payload
            // geometry; a host still at its old height centers the new content.
            reconcile(width:width)
            // A heading/grouping change can move payload inside a row even if
            // its total height is unchanged. Restore after actual host layout.
            if let request = navigation,valid(request) { restoreNavigation(request) }
            else if let anchor { restoreReading(anchor) }
            reconcile(width:width)
            if !changed { returnToEditor();revealNewEditor() }
            // Something above grew: the reader is now simply further up.
            if heldNearEnd,!NativeScrollVisibility.isAtBottom(content:document.bounds,visible:scroll.documentVisibleRect,flipped:true) { heldNearEnd = false }
            lastClip = scroll.documentVisibleRect;retainedAnchor = captureAnchor()
#if DEBUG
            traceViewport("commit-end",anchor:anchor)
            maxHosted = max(maxHosted,liveHosts.allObjects.count)
#endif
            reportViewport()
            // A real height change can expose another row. This is driven by
            // geometry changes, not elapsed time or a fixed scroll retry loop.
            if !changed || !followsContextEnd { contextEndInput = nil }
            if !changed, let parent, !parent.inThread, let scope = state.scope {
                autoload.settled(model: parent.model, reader: scope.token, content: document.bounds, visible: scroll.documentVisibleRect, flipped: true)
            }
            if changed { schedule() } else { prepareRows() }
        }
        private func reconcile(width:CGFloat) {
            guard let document,let scroll else { return }
            let visible = document.intersecting(scroll.documentVisibleRect)
            var orderedRows:[NativeTableTimelineState.Row] = []
            if let first = visible.first,let last = visible.last {
                let needed = max(0,first-1)...min(document.numberOfRows-1,last+1)
                let near = nearbyRows(around:needed)
                ahead.formIntersection(near.map { document.canonicalRows[$0] })
                for index in near {
                    let row = document.canonicalRows[index]
                    if needed.contains(index) || ahead.contains(row) { ahead.insert(row);orderedRows.append(row) }
                }
            }
            if let row = retainedEditorRow(),!orderedRows.contains(row) {
                // The viewport/overscan window is contiguous. Its one leased
                // row can only precede or follow it; do not allocate a second
                // rank map for every loaded post on each geometry pass.
                if let first = orderedRows.first,let leasedIndex = document.canonicalRows.firstIndex(of:row),
                   let firstIndex = document.canonicalRows.firstIndex(of:first),leasedIndex < firstIndex {
                    orderedRows.insert(row,at:0)
                } else { orderedRows.append(row) }
            }
            // Sound goes on while its message is scrolled out of sight, as in other chat apps.
            if let playing = parent?.model.playingInlineAudioPostIDs,!playing.isEmpty {
                orderedRows += document.containers.keys.filter { $0.messageID.map(playing.contains) == true && !orderedRows.contains($0) && document.canonicalRows.contains($0) }
            }
            noteSheet()
            orderedRows += sheetRows.filter { document.containers[$0] != nil && keepsForSheet($0) && !orderedRows.contains($0) }
            let wanted = Set(orderedRows)
            for row in Array(document.containers.keys) where !wanted.contains(row) {
                document.containers.removeValue(forKey:row)?.clear()
            }
            for row in orderedRows {
                guard let index = document.canonicalRows.firstIndex(of:row) else { continue }
                let container:Cell
                if let existing = document.containers[row] { container = existing }
                else { container = Cell(row:row);document.containers[row] = container;document.addSubview(container) }
                container.frame = document.rect(ofRow:index)
                configure(container,width:width)
                container.layoutSubtreeIfNeeded()
            }
            // Keep native child order chronological without detaching a host
            // (which would discard its editor, focus and undo state).
            var ranks = Dictionary(uniqueKeysWithValues:document.canonicalRows.enumerated().compactMap { index,row in
                document.containers[row].map { (ObjectIdentifier($0),index) }
            })
            withUnsafeMutablePointer(to:&ranks) { pointer in
                document.sortSubviews({ first,second,context in
                    guard let context else { return .orderedSame }
                    let ranks = context.assumingMemoryBound(to:[ObjectIdentifier:Int].self).pointee
                    let left = ranks[ObjectIdentifier(first)] ?? Int.max,right = ranks[ObjectIdentifier(second)] ?? Int.max
                    return left < right ? .orderedAscending : (left > right ? .orderedDescending : .orderedSame)
                },context:UnsafeMutableRawPointer(pointer))
            }
#if DEBUG
            maxHosted = max(maxHosted,liveHosts.allObjects.count)
#endif
        }
        /// Up to one screen on both sides, nearest first when there are too many small rows.
        private func nearbyRows(around needed:ClosedRange<Int>)->ClosedRange<Int> {
            guard let document,let scroll else { return needed }
            let clip = scroll.documentVisibleRect
            var low = needed.lowerBound,high = needed.upperBound
            while high-low+1 < Self.hostedLimit {
                let up = low > 0 && document.rect(ofRow:low-1).maxY > clip.minY-clip.height
                let down = high < document.numberOfRows-1 && document.rect(ofRow:high+1).minY < clip.maxY+clip.height
                guard up || down else { break }
                let nearerAbove = clip.minY-document.rect(ofRow:max(0,low-1)).maxY <= document.rect(ofRow:min(document.numberOfRows-1,high+1)).minY-clip.maxY
                if up && (!down || nearerAbove) { low -= 1 } else { high += 1 }
            }
            return low...high
        }
        private static let hostedLimit = 20
        /// Draws one nearby row, or measures one distant row, and leaves the rest for the next turn.
        private func prepareRows() {
            guard !preparing else { return };preparing = true
            DispatchQueue.main.asyncAfter(deadline:.now()+0.004) { [weak self] in
                guard let self else { return };self.preparing = false
                guard self.current(),let document = self.document,let scroll = self.scroll,scroll.window != nil,!self.queued,
                      self.parent?.model.activeMessageEditor == nil else { return }
                let visible = document.intersecting(scroll.documentVisibleRect)
                guard let first = visible.first,let last = visible.last else { return }
                let near = self.nearbyRows(around:max(0,first-1)...min(document.numberOfRows-1,last+1))
                let above = Array(near.prefix { $0 < first }.reversed()),below = Array(near.drop { $0 <= last })
                let order = self.movesUp ? above+below : below+above
                if let next = order.first(where:{ document.containers[document.canonicalRows[$0]] == nil }) {
                    self.ahead.insert(document.canonicalRows[next]);self.schedule();return
                }
                self.measureDistantRow(document:document,scroll:scroll,from:first)
            }
        }
        private func measureDistantRow(document:Document,scroll:NSScrollView,from first:Int) {
            let width = scroll.contentSize.width
            guard !gesture,ProcessInfo.processInfo.systemUptime-lastInput >= 0.15 else {
                if !gesture { DispatchQueue.main.asyncAfter(deadline:.now()+0.15) { [weak self] in self?.prepareRows() } }
                return
            }
            func revision(_ row:NativeTableTimelineState.Row)->Int { row.messageID.flatMap { presentations[$0] } ?? 0 }
            func known(_ row:NativeTableTimelineState.Row)->Bool {
                state.heights[row] != nil || premeasured[row].map { $0.revision == revision(row) && $0.width == width } == true
            }
            let rows = document.canonicalRows
            let next = rows.prefix(first).last { !known($0) } ?? rows.dropFirst(first).first { !known($0) }
            if let next,let parent,let root = content(for:next) {
                let host = NSHostingView(rootView:AnyView(root.environment(\.nativeChatStyle,parent.style)
                    .environment(\.colorScheme,parent.colorScheme).frame(width:width,alignment:.leading)))
                host.sizingOptions = [.intrinsicContentSize]
                premeasured[next] = Premeasured(height:Double(host.fittingSize.height),revision:revision(next),width:width)
                prepareRows();return
            }
            guard !premeasured.isEmpty,let ticket = state.ticket else { return }
            // One correction for the whole page, instead of one for each message that comes into view.
            let scale = Double(max(1,document.window?.backingScaleFactor ?? 1)),measured = premeasured
            premeasured = [:]
            for (row,value) in measured where state.heights[row] == nil && value.revision == revision(row) && value.width == width {
                state.commit(height:value.height,for:row,ticket:ticket,scale:scale)
            }
            schedule()
        }
        private func retainedEditorRow()->NativeTableTimelineState.Row? {
            guard let lease = editorLease else { return nil }
            if parent?.model.activeMessageEditor == nil { finishEditorLease(lease);return nil }
            guard current(),let parent,let document,lease.scope == state.scope,
                  parent.model.activeMessageEditor == lease.owner,let channel = lease.scope.channel,parent.model.canRead(channel),
                  state.rows.contains(lease.row),document.canonicalRows.contains(lease.row),let cell = document.containers[lease.row],ObjectIdentifier(cell) == lease.cellID,
                  cell.editorHostEpoch == lease.epoch,let host = cell.host,ObjectIdentifier(host) == lease.hostID else {
                editorLease = nil;return nil
            }
            return lease.row
        }
        private func returnToEditor() {
            guard let parent,parent.model.parkedEditScrollRequest != nil,parent.model.editorIsOutOfView(inThread:parent.inThread),editorLease != nil else { return }
            parent.model.parkedEditScrollRequest = nil
            editorLease?.needsInitialReveal = true;editorLease?.takesKeyboard = true
        }
        private func revealNewEditor() {
            func editorField(in view: NSView) -> NativeComposerText.SizingScroll? {
                if let field = view as? NativeComposerText.SizingScroll { return field }
                return view.subviews.lazy.compactMap(editorField).first
            }
            guard let lease = editorLease, lease.needsInitialReveal,
                  let document, let scroll, let cell = document.containers[lease.row],
                  let field = editorField(in: cell), field.bounds.height > 0 else { return }
            let frame = field.convert(field.bounds, to: document)
            let clip = scroll.documentVisibleRect
            editorLease?.needsInitialReveal = false
            if lease.takesKeyboard { editorLease?.takesKeyboard = false;_ = document.window?.makeFirstResponder(field.documentView) }
            guard frame.minY < clip.minY || frame.maxY > clip.maxY else { return }
            // Opening Edit takes precedence over the message that originally
            // centered this page. Subsequent scrolling still belongs to the reader.
            navigation = nil
            contextEndInput = nil
            let top = min(frame.minY, max(clip.minY, frame.maxY - clip.height))
            scroll.contentView.scroll(to: NSPoint(x: clip.minX, y: top))
            scroll.reflectScrolledClipView(scroll.contentView)
            schedule()
        }
        private func finishEditorLease(_ lease:EditorLease) {
            editorLease = nil
            // The inline editor can be much shorter than an image or attachment.
            // AppKit clamps the clip while editing. Recover the reading position
            // once the original row is measured again, unless the reader moved on.
            guard current(),state.scope == lease.scope,parent?.model.activeMessageEditor == nil,
                  let reading = lease.readingBeforeEdit,let document,let scroll,
                  state.rows.contains(lease.row),let index = document.canonicalRows.firstIndex(of:lease.row),
                  document.rect(ofRow:index).intersects(scroll.documentVisibleRect) else { return }
            pendingAnchor = reading
            schedule()
        }
        private func editorChanged(owner:UUID,active:Bool,row:NativeTableTimelineState.Row,scope:NativeTableTimelineState.Scope,
                                   cell:Cell,host:NSHostingView<AnyView>,epoch:UUID) {
            guard current(),let parent,let document,state.scope == scope,state.rows.contains(row),
                  document.containers[row] === cell,cell.editorHostEpoch == epoch,cell.host === host else { return }
            if active {
                guard parent.model.activeMessageEditor == owner,let channel = scope.channel,parent.model.canRead(channel) else { return }
                if editorLease?.owner != owner {
                    editorLease = EditorLease(row:row,owner:owner,scope:scope,cellID:ObjectIdentifier(cell),hostID:ObjectIdentifier(host),epoch:epoch,readingBeforeEdit:captureAnchor())
                }
            } else if parent.model.activeMessageEditor != owner,let lease = editorLease,lease.owner == owner,lease.row == row,
                      lease.cellID == ObjectIdentifier(cell),lease.hostID == ObjectIdentifier(host),lease.epoch == epoch {
                finishEditorLease(lease)
            } else { return }
            schedule()
        }
        private func content(for row:NativeTableTimelineState.Row)->AnyView? {
            guard let parent else { return nil }
            let source = parent.source
            let root:AnyView
            switch row {
            case .top:root = AnyView(Color.clear.frame(height:20))
            case .bottom:root = AnyView(Color.clear.frame(height:21))
            case .older:
                if parent.inThread {
                    let scope = source.scope
                    root = AnyView(Button(source.loading ? "Loading…" : "Load earlier replies") { [weak model = parent.model] in
                        Task {
                            guard let model,model.accountGeneration == scope.account,model.selection == scope.channel,
                                  model.nativeThreadViewportToken == scope.token,model.threadRoot?.id == scope.rootID else { return }
                            await model.loadOlderReplies()
                        }
                    }.buttonStyle(NativeLinkButtonStyle()).disabled(source.loading).frame(maxWidth:.infinity).padding(.horizontal,16).padding(.bottom,8))
                } else {
                    root = AnyView(Button("Load earlier messages") { [weak model = parent.model] in Task { await model?.loadOlder() } }.disabled(parent.model.loadingHistory).frame(maxWidth:.infinity).padding(.horizontal,16).padding(.bottom,8))
                }
            case .newer:
                if parent.inThread {
                    let scope = source.scope
                    root = AnyView(Button("Load newer replies") { [weak model = parent.model] in
                        Task {
                            guard let model,model.accountGeneration == scope.account,model.selection == scope.channel,
                                  model.nativeThreadViewportToken == scope.token,model.threadRoot?.id == scope.rootID else { return }
                            await model.loadNewerReplies()
                        }
                    }.buttonStyle(NativeLinkButtonStyle()).disabled(source.loading).frame(maxWidth:.infinity).padding(.horizontal,16).padding(.bottom,8))
                } else {
                    root = AnyView(NativeNewerMessagesButton(model: parent.model, reader: parent.model.historyViewportToken).padding(.horizontal,16).padding(.bottom,8))
                }
            case .introduction:
                // The view observes the model itself, so an edited bot note resizes this row like any other content.
                root = AnyView(NativeConversationIntroduction(model: parent.model).padding(.horizontal,24).padding(.bottom,8))
            case .empty:
                if parent.inThread { root = AnyView(Text("No replies yet.").foregroundColor(NativeChatColors.muted).padding(.horizontal,16).padding(.bottom,8)) }
                else { root = AnyView(NativeEmptyConversationText(model: parent.model).padding(.horizontal,24).padding(.bottom,8)) }
            case .threadDivider:root = AnyView(NativeThreadReplyDivider(count: parent.model.openThreadReplyCount).padding(.horizontal,16).padding(.bottom,8))
            case .threadLatest:
                let scope = source.scope
                root = AnyView(Button("Back to latest replies") { [weak model = parent.model] in
                    Task {
                        guard let model,model.accountGeneration == scope.account,model.selection == scope.channel,
                              model.nativeThreadViewportToken == scope.token,let thread = model.threadRoot,thread.id == scope.rootID else { return }
                        await model.returnToLatestThreadReplies(reader: scope.token)
                    }
                }.buttonStyle(NativeLinkButtonStyle()).disabled(source.loading || parent.model.isEditingMessage).frame(maxWidth:.infinity).padding(.horizontal,16).padding(.bottom,8))
            case let .threadRoot(id):
                guard parent.inThread,let thread = source.root,thread.id == id else { return nil }
                var content = NativeVirtualThreadRowContent(post:thread,previous:nil,root:thread,model:parent.model,isRoot:true)
#if DEBUG
                content.fixtureEditor = parent.fixtureEditors[id];content.fixtureShowActions = parent.fixtureActionPosts.contains(id)
#endif
                root = AnyView(content.environment(\.nativeContainedMessageActions,true).padding(.horizontal,16).padding(.bottom,8))
            case let .post(id):
                guard let post = posts[id] else { return nil }
                if parent.inThread {
                    var content = NativeVirtualThreadRowContent(post:post,previous:previous[id].flatMap { posts[$0] },root:source.root,model:parent.model)
#if DEBUG
                    content.fixtureEditor = parent.fixtureEditors[id];content.fixtureShowActions = parent.fixtureActionPosts.contains(id)
#endif
                    root = AnyView(content.environment(\.nativeContainedMessageActions,true).padding(.horizontal,16).padding(.bottom,8))
                } else {
                    var content = NativeTimelineRowContent(post:post,previous:previous[id].flatMap { posts[$0] },model:parent.model)
#if DEBUG
                    content.fixtureEditor = parent.fixtureEditors[id];content.fixtureShowActions = parent.fixtureActionPosts.contains(id)
#endif
                    root = AnyView(content.environment(\.nativeContainedMessageActions,true).padding(.horizontal,16).padding(.bottom,8))
                }
            }
            return root
        }
        private func configure(_ container:Cell,width:CGFloat) {
            guard let parent else { return }
            let source = parent.source
            let revision:Int
            switch container.identity {
            case let .post(id), let .threadRoot(id): revision = presentations[id] ?? 0
            case .threadDivider: revision = parent.model.openThreadReplyCount.hashValue
            case .threadLatest: revision = (source.loading || parent.model.isEditingMessage).hashValue
            default: revision = source.loading.hashValue
            }
            guard container.host == nil || container.revision != revision || container.width != width else { return }
            guard let root = content(for:container.identity) else { return }
            let host:NSHostingView<AnyView>
            if let existing = container.host { host = existing }
            else {
                let created = Host(rootView:AnyView(EmptyView()))
                // The list only reads one height. Minimum and maximum sizes would be worked out again on every pass.
                created.sizingOptions = [.intrinsicContentSize]
                created.invalidated = { [weak self,weak container,weak created] in
                    guard let self,let container,let created,self.current(),self.document?.containers[container.identity] === container,container.host === created else { return }
                    container.needsMeasure = true
                    if !self.measuring { self.schedule() }
                }
                created.messageMenu = { [weak self,weak container] event in container.flatMap { self?.messageMenu(in:$0,at:event.locationInWindow) } }
#if DEBUG
                liveHosts.add(created)
#endif
                container.host = created;container.addSubview(created);host = created
            }
            let scope = source.scope,row = container.identity,epoch = container.editorHostEpoch
            let change:NativeMessageEditorHostingChange = { [weak self,weak container,weak host] owner,active in
                guard let self,let container,let host else { return }
                self.editorChanged(owner:owner,active:active,row:row,scope:scope,cell:container,host:host,epoch:epoch)
            }
            container.editorChange = change
            host.rootView = AnyView(root.environment(\.nativeMessageEditorHostingChanged,change)
                .environment(\.nativeChatStyle,parent.style).environment(\.colorScheme,parent.colorScheme).frame(width:width,alignment:.leading))
            container.revision = revision;container.width = width;container.needsMeasure = true
            container.host?.frame = container.bounds
        }
        /// The message box is locked during an edit, so an edit that was scrolled away needs a notice.
        private func reportHiddenEditor(in document:Document,clip:NSRect) {
            guard let parent else { return }
            var hidden:NativeHiddenMessageEditor?
            if let lease = editorLease,!lease.needsInitialReveal,let index = document.canonicalRows.firstIndex(of:lease.row) {
                let rect = document.rect(ofRow:index)
                if rect.intersection(clip).height < min(20,rect.height) { hidden = .init(owner:lease.owner,inThread:parent.inThread) }
            }
            guard hidden != nil || parent.model.hiddenMessageEditor?.inThread == parent.inThread,parent.model.hiddenMessageEditor != hidden else { return }
            parent.model.hiddenMessageEditor = hidden
        }
        private func reportViewport() {
            guard current(),let parent,let document,let scroll,let scope = state.scope else { return }
            let source = parent.source
            let clip = scroll.documentVisibleRect
            let lastVisible = (source.items.last ?? source.root).map { post in
                let row:NativeTableTimelineState.Row = source.items.isEmpty && parent.inThread ? .threadRoot(post.id) : .post(post.id)
                guard let index = document.canonicalRows.firstIndex(of:row),state.heights[row] != nil else { return false }
                return document.rect(ofRow:index).intersects(clip) && document.containers[row]?.host != nil
            } ?? false
            let bottom = lastVisible && NativeScrollVisibility.isAtBottom(content:document.bounds,visible:clip,flipped:true)
            // Every new message at the end counts, not only arriving there.
            let newest = bottom ? (source.items.last ?? source.root)?.id : nil
            if lastReportedBottom != bottom || newest != lastReportedNewest {
                lastReportedBottom = bottom;lastReportedNewest = newest;parent.onBottomChanged(bottom)
            }
            reportHiddenEditor(in:document,clip:clip)
            var firstVisible: Int64?, messageTop: CGFloat = 0
            defer { if !parent.inThread { parent.paging?.date.show(firstVisible, messageTop: messageTop, model: parent.model, reader: scope.token) } }
            var reported = false
            for index in document.intersecting(clip) {
                let row = document.canonicalRows[index],rect = document.rect(ofRow:index)
                guard case let .post(id) = row,rect.intersection(clip).height >= min(20,rect.height),document.containers[row]?.host != nil else { continue }
                // The date names the first message that can be read, without the space below it.
                let readable = max(0,min(rect.maxY - 8,clip.maxY) - max(rect.minY,clip.minY)) >= min(20,rect.height - 8)
                if readable,!parent.inThread { firstVisible = id;messageTop = rect.minY + NativeTimelineDayDivider.height - clip.minY }
                if !reported {
                    reported = true
                    if parent.inThread {
                        guard let root = scope.rootID,let channel = scope.channel else { return }
                        parent.model.noteThreadViewport(postID:id,atBottom:bottom,token:scope.token,account:scope.account,channelID:channel,rootID:root)
                    } else {
                        parent.model.noteTimelineViewport(postID:id,atBottom:bottom,token:scope.token,account:scope.account,channelID:scope.channel)
                    }
                }
                if readable { break }
            }
        }
#if DEBUG
        private func diagnostics()->[String:Any] {
            let live = liveHosts.allObjects.count
            let order = document.map { document in document.subviews.compactMap { view in
                (view as? Cell).flatMap { document.canonicalRows.firstIndex(of:$0.identity) }
            } } ?? []
            return ["hosted_cells":live,"attached_hosted_cells":document?.containers.values.filter { $0.host != nil }.count ?? 0,"max_hosted_cells":max(maxHosted,live),
                    "height_commits":heightCommits,"cache_entries":state.heights.count,"row_count":state.rows.count,"width_pixels":state.widthPixels,
                    "account":state.scope?.account ?? -1,"channel":state.scope?.channel.map(String.init) ?? "nil","token":state.scope?.token.uuidString ?? "nil",
                    "root_id":state.scope?.rootID.map(String.init) ?? "nil","in_thread":parent?.inThread ?? false,
                    "input_generation":String(state.inputGeneration),"automatic_row_heights":false,"prototype_only":true,"geometry_owner":"prefix-sum-document",
                    "hosted_subview_order":order,"host_order_is_canonical":order == order.sorted(),"viewport_events":viewportEvents]
        }
        private func traceViewport(_ event:String,anchor:ReadingAnchor? = nil) {
            guard parent?.traceViewportGeometry == true,let scroll,let document else { return }
            viewportEvents.append(["event":event,"time":ProcessInfo.processInfo.systemUptime,"transaction":transaction,
                "clip":NSStringFromRect(scroll.documentVisibleRect),"last_clip":lastClip.map(NSStringFromRect) ?? "nil", "document":NSStringFromRect(document.bounds),
                "anchor":String(describing:anchor),"retained":String(describing:retainedAnchor),"pending":String(describing:pendingAnchor),"input":String(state.inputGeneration)])
            if viewportEvents.count > 64 { viewportEvents.removeFirst(viewportEvents.count-64) }
        }
#endif
        deinit { tokens.forEach(NotificationCenter.default.removeObserver) }
    }
}
