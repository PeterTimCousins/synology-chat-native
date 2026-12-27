import AppKit
import UserNotifications
import OSLog

struct ChatNotificationMessage: Equatable {
    let channelID: Int64
    let postID: Int64
    let threadID: Int64?
    let title: String
    let body: String
    let sound: Bool
    /// Server time of the message; zero for a reminder, which reading does not settle.
    var postTime: Double = 0
    /// Set for an image whose thumbnail may be shown with the notification.
    var showsImage = false
    /// The conversation accepts messages, so the notification offers Reply and Mark as Read.
    var allowsReply = false
    /// Until the conversation is known, a reply to it is never written to disk.
    var encrypted = true

    static func make(event: ChatLiveEvent, preferences: ChatNotificationPreferences?,
                     currentUserID: Int64?, visibleChannelID: Int64?, visibleThreadID: Int64? = nil, channelTitle: String, contentIsEncrypted: Bool = false, now:Date = Date(),accountTimeZone:TimeZone? = nil,personalReminderChannelID:Int64? = nil,language:NativeInterfaceLanguage = NativeInterfaceLanguageRuntime.current,bundle:Bundle? = nil,
                     sender: ((ChatPost) -> String?)? = nil, titleNamesSender: ((ChatPost) -> Bool)? = nil,
                     mentionNames: [Int64: String] = [:], systemText: ((ChatPost, Bool) -> String?)? = nil) -> Self? {
        func object(_ key:String,_ value:String)->String { NativeLocalizedStrings.object(key,value,language:language,bundle:bundle ?? NativeLocalizedStrings.resourceBundle) }
        if preferences?.pausesAlerts(at:now,timeZone:accountTimeZone) == true { return nil }
        let normalized = event.normalized
        guard let currentUserID, normalized.name == "client.notification.create", let value = normalized.payload["post"],
              let data = try? JSONEncoder().encode(value), let post = try? JSONDecoder().decode(ChatPost.self, from: data),
              post.id > 0,post.channel_id > 0,(post.delete_at ?? 0) == 0 else { return nil }
        let reminder = post.channel_id == personalReminderChannelID && post.props?.forward?.isReminder == true
        guard post.creator_id != currentUserID || reminder else { return nil }
        let isVisible = post.channel_id == visibleChannelID
            && (post.isReply ? post.thread_id == visibleThreadID : visibleThreadID == nil)
        // The reader can already see it. The account's browser-active preference only affects phones.
        if isVisible { return nil }
        let preview = preferences?.notification_showmessage == true
        // With previews on, a one-to-one title is already the sender's name.
        let named = preview && titleNamesSender?(post) == true
        let body = ChatNotificationText(post: post, sender: reminder || named ? nil : sender?(post), preview: preview,
            encrypted: contentIsEncrypted, reminder: reminder, mentionNames: mentionNames,
            systemText: systemText?(post, preview), language: language, bundle: bundle).body
        return .init(channelID: post.channel_id, postID: post.id, threadID: post.isReply ? post.thread_id : nil,
                     title: preview ? (reminder ? object("Reminder · %@",channelTitle) : channelTitle) : "Synology Chat", body: body, sound: preferences?.notification_mute == false,
                     postTime: reminder ? 0 : post.create_at, showsImage: preview && !contentIsEncrypted && post.type == "file" && post.file_props?.is_image == true)
    }
}

struct ChatNotificationDestination: Equatable {
    let accountScope: String
    let channelID: Int64
    let postID: Int64
    let threadID: Int64?
    /// Server time of the notified message, or zero.
    let postTime: Double
    let encrypted: Bool

    init?(userInfo: [AnyHashable: Any]) {
        guard let scope = userInfo["nativeAccountScope"] as? String, ChatNotificationAccountScope.isValid(scope),
              let channel = (userInfo["nativeChannelID"] as? String).flatMap(Int64.init), channel > 0,
              let post = (userInfo["nativePostID"] as? String).flatMap(Int64.init), post > 0 else { return nil }
        if let value = userInfo["nativeThreadID"], !(value is String) { return nil }
        let rawThread = userInfo["nativeThreadID"] as? String ?? ""
        let thread = Int64(rawThread)
        guard rawThread.isEmpty || (thread != nil && thread! > 0) else { return nil }
        accountScope = scope; channelID = channel; postID = post
        threadID = thread == post ? nil : thread
        postTime = (userInfo["nativePostTime"] as? String).flatMap(Double.init).flatMap { $0.isFinite ? $0 : nil } ?? 0
        encrypted = userInfo["nativeEncrypted"] as? String != "0"
    }
}

@MainActor
final class NativeChatNotifications: NSObject, ObservableObject, UNUserNotificationCenterDelegate {
    private enum Status:Equatable { case disabled,enabled,blocked,failed }
    @Published private var statusState = Status.disabled
    var status:String {
        let key:String
        switch statusState {
        case .disabled: key = "Enable notifications"
        case .enabled: key = "Notifications enabled"
        case .blocked: key = "Notifications blocked in System Settings"
        case .failed: key = "Could not enable notifications"
        }
        return NativeLocalizedStrings.text(key,language:interfaceLanguage,bundle:localizationBundle ?? NativeLocalizedStrings.resourceBundle)
    }
    var hasStatusNotice:Bool { statusState == .blocked || statusState == .failed }
    func diagnosticText(_ diagnostic:NativeNotificationDiagnostic)->String {
        diagnostic.text(language:interfaceLanguage,bundle:localizationBundle)
    }
    var testMessageBody:String {
        NativeLocalizedStrings.text("Notification delivery test",language:interfaceLanguage,bundle:localizationBundle ?? NativeLocalizedStrings.resourceBundle)
    }
    private let interfaceLanguage:NativeInterfaceLanguage
    private let localizationBundle:Bundle?
    private var initializedCenter: UNUserNotificationCenter?
    private var center: UNUserNotificationCenter {
        if let initializedCenter { return initializedCenter }
        let value = UNUserNotificationCenter.current()
        initializedCenter = value
        return value
    }
    private weak var previousDelegate: (any UNUserNotificationCenterDelegate)?
    private var enabled = false
    /// Local authorization/setting state, independent of presentation text and delivery scope.
    var isEnabled:Bool { enabled }
    /// macOS refuses this app's notifications. The person's own choice stays as it is.
    var isBlocked:Bool { enabled && statusState == .blocked }
    var onPermissionChange: (() -> Void)?
    private var activationObserver: NSObjectProtocol?
    private var authorizationAttempt = UUID()
    private var badgeCount = 0
    private var badgeTask: Task<Void, Never>?
    private let badgeLog = Logger(subsystem: "com.costwisegroup.synology-chat-native.api-preview", category: "native-badge")
    private let deliveryLog = Logger(subsystem: "com.costwisegroup.synology-chat-native.api", category: "native-delivery")
    private var deliverySession = ChatNotificationDeliverySession()
    private let submitOverride: ((UNNotificationRequest) async throws -> Void)?
    private let removeOverride: (([String]) -> Void)?
    private let authorizeOverride: (() async throws -> Bool)?
    private let permissionOverride: (() async -> UNAuthorizationStatus)?
    private let deliveredOverride: (() async -> [ChatDeliveredNotification])?
    private let attentionOverride: (() -> Void)?
    private let applicationIsActive: () -> Bool
    private var readReview = ChatNotificationReadReview()
    /// Deleted messages, which must not appear when their notification is still being prepared.
    private var withdrawn: Set<Int64> = []
    var onDelivery: ((NativeNotificationDiagnostic) -> Void)?
    var onOpen: ((ChatNotificationDestination) -> Void)?
    var onReply: ((ChatNotificationDestination, String) -> Void)?
    var onMarkRead: ((ChatNotificationDestination) -> Void)?
    static let replyCategory = "native.message", replyAction = "native.reply", readAction = "native.read"
    static func categories() -> Set<UNNotificationCategory> {
        [.init(identifier: replyCategory, actions: [
            UNTextInputNotificationAction(identifier: replyAction, title: NativeLocalizedStrings.text("Reply"), options: [],
                                          textInputButtonTitle: NativeLocalizedStrings.text("Send"), textInputPlaceholder: NativeLocalizedStrings.text("Message")),
            UNNotificationAction(identifier: readAction, title: NativeLocalizedStrings.text("Mark as Read"), options: [])
        ], intentIdentifiers: [])]
    }
    /// Dismissing a notification, or an action this version does not know, must do nothing.
    func respond(action: String, text: String?, userInfo: [AnyHashable: Any]) {
        guard let destination = ChatNotificationDestination(userInfo: userInfo) else { return }
        switch action {
        case UNNotificationDefaultActionIdentifier: onOpen?(destination)
        case Self.replyAction: if let text { onReply?(destination, text) }
        case Self.readAction: onMarkRead?(destination)
        default: break
        }
    }

    init(submit: ((UNNotificationRequest) async throws -> Void)? = nil, remove: (([String]) -> Void)? = nil,
         authorize: (() async throws -> Bool)? = nil, permission: (() async -> UNAuthorizationStatus)? = nil,language:NativeInterfaceLanguage = NativeInterfaceLanguageRuntime.current,bundle:Bundle? = nil,
         delivered: (() async -> [ChatDeliveredNotification])? = nil, requestAttention: (() -> Void)? = nil,
         applicationIsActive: @escaping () -> Bool = { NSApp?.isActive ?? true }) {
        interfaceLanguage = language;localizationBundle = bundle
        submitOverride = submit; removeOverride = remove
        authorizeOverride = authorize; permissionOverride = permission
        deliveredOverride = delivered; attentionOverride = requestAttention
        self.applicationIsActive = applicationIsActive
        super.init()
    }

    func activateAccount(scope: String?) {
        authorizationAttempt = UUID()
        deliverySession.activate(scope: scope)
        readReview = .init()
        removeObsoleteDelivered(keepSameAccount: true)
    }
    func suspendAccount() { authorizationAttempt = UUID(); deliverySession.suspend(); withdrawn = [] }

    /// Install before authentication finishes so a launch triggered by a click can queue its destination.
    func prepareForResponses() {
        if center.delegate !== self { previousDelegate = center.delegate; center.delegate = self; center.setNotificationCategories(Self.categories()) }
    }

    /// macOS has not asked this person yet, so notifications that were on elsewhere are off here.
    private(set) var neverAsked = false
    func enable(requestPermission: Bool = true) async {
        let attempt = UUID()
        authorizationAttempt = attempt; neverAsked = false
        do {
            var status = UNAuthorizationStatus.denied
            if let authorizeOverride { status = try await authorizeOverride() ? .authorized : .denied }
            else if requestPermission {
                do { if try await center.requestAuthorization(options: [.alert, .sound, .badge]) { status = .authorized } }
                // macOS reports an earlier refusal as an error.
                catch let error as UNError where error.code == .notificationsNotAllowed { }
            } else { status = await currentPermission() ?? .notDetermined }
            guard attempt == authorizationAttempt, !Task.isCancelled else { return }
            // macOS was never asked, for example on a new Mac. Asking needs the person's own click.
            guard status != .notDetermined else { enabled = false; statusState = .disabled; neverAsked = true; return }
            if submitOverride == nil { prepareForResponses() }
            // Refused by macOS is not the same as switched off here: delivery resumes once it is allowed.
            enabled = true
            statusState = status == .denied ? .blocked : .enabled
            watchPermission()
        } catch {
            guard attempt == authorizationAttempt, !Task.isCancelled else { return }
            enabled = false
            statusState = .failed
        }
    }

    private func currentPermission() async -> UNAuthorizationStatus? {
        if let permissionOverride { return await permissionOverride() }
        // Checks and tests without a real notification center must not create one.
        guard submitOverride == nil, authorizeOverride == nil else { return nil }
        return await center.notificationSettings().authorizationStatus
    }

    /// Follows a change made in System Settings, without asking for permission.
    func refreshPermission() async {
        guard enabled else { return }
        guard let status = await currentPermission(), enabled else { return }
        let state: Status = status == .denied || status == .notDetermined ? .blocked : .enabled
        guard statusState != state else { return }
        statusState = state
        onPermissionChange?()
    }

    private func watchPermission() {
        guard activationObserver == nil else { return }
        activationObserver = NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in await self?.refreshPermission() }
        }
    }
    deinit { if let activationObserver { NotificationCenter.default.removeObserver(activationObserver) } }

    func disable() {
        enabled = false
        statusState = .disabled
        if let center = initializedCenter, center.delegate === self { center.delegate = previousDelegate }
        reset()
    }

    func reset() {
        authorizationAttempt = UUID()
        deliverySession.reset(); withdrawn = []
        removeObsoleteDelivered(keepSameAccount: false)
    }

    private func removeObsoleteDelivered(keepSameAccount: Bool) {
        // Headless API/model consumers never install a notification center.
        // Do not create one merely to clear notifications they could not deliver.
        guard let center = initializedCenter else { return }
        // Remove only this client's delivered notifications, preserving the wrapper's notifications.
        center.getDeliveredNotifications { [weak self] items in
            Task { @MainActor in
                guard let self else { return }
                let ids = items.filter { item in
                    self.deliverySession.shouldRemove(identifier: item.request.identifier,
                        userInfo: item.request.content.userInfo, keepSameAccount: keepSameAccount)
                }.map(\.request.identifier)
                self.removeRequests(ids)
            }
        }
    }

    /// Reading a conversation, here or on another device, also clears its
    /// notifications. Opening one from Notification Center still works meanwhile.
    func reviewRead(_ channels: [ChatChannel], requestedAt: Date) {
        guard let scope = deliverySession.scope else { return }
        let update = readReview.update(channels, requestedAt: requestedAt)
        guard !update.isEmpty else { return }
        func remove(_ items: [ChatDeliveredNotification]) {
            // Another account may have signed in while macOS answered.
            guard deliverySession.scope == scope else { return }
            removeRequests(items.filter { update.covers($0, scope: scope) }.map(\.identifier))
        }
        if let deliveredOverride { Task { remove(await deliveredOverride()) }; return }
        guard let center = initializedCenter else { return }
        center.getDeliveredNotifications { items in
            let listed = items.map { ChatDeliveredNotification(identifier: $0.request.identifier, userInfo: $0.request.content.userInfo, date: $0.date) }
            Task { @MainActor in remove(listed) }
        }
    }

    /// The sender deleted this message or the first message of this thread, so its text must not stay readable.
    func withdraw(postID: Int64, channelID: Int64) {
        withdrawn.insert(postID)
        guard let scope = deliverySession.scope else { return }
        func remove(_ items: [ChatDeliveredNotification]) {
            removeRequests(items.filter { item in
                guard item.identifier.hasPrefix("native-api:"), let destination = ChatNotificationDestination(userInfo: item.userInfo) else { return false }
                return destination.accountScope == scope && destination.channelID == channelID && (destination.postID == postID || destination.threadID == postID)
            }.map(\.identifier))
        }
        if let deliveredOverride { Task { remove(await deliveredOverride()) }; return }
        guard let center = initializedCenter else { return }
        center.getDeliveredNotifications { items in
            let listed = items.map { ChatDeliveredNotification(identifier: $0.request.identifier, userInfo: $0.request.content.userInfo, date: $0.date) }
            Task { @MainActor in remove(listed) }
        }
    }
    private func isWithdrawn(_ message: ChatNotificationMessage) -> Bool {
        withdrawn.contains(message.postID) || message.threadID.map(withdrawn.contains) == true
    }

    /// VoiceOver does not mention a new row while the person stays in the message box.
    func announceVisible(_ message: ChatNotificationMessage) {
        guard NSWorkspace.shared.isVoiceOverEnabled, applicationIsActive(), !isWithdrawn(message), let app = NSApp else { return }
        NSAccessibility.post(element: app.mainWindow ?? app as Any, notification: .announcementRequested,
                             userInfo: [.announcement: message.body, .priority: NSAccessibilityPriorityLevel.medium.rawValue])
    }

    /// True when the message was read here or on another device since its event arrived.
    func wasRead(_ message: ChatNotificationMessage, channel: ChatChannel?, receivedAt: Date) -> Bool {
        // Viewing a conversation does not read its threads.
        if let thread = message.threadID { return readReview.threadWasRead(thread, after: receivedAt) }
        guard message.postTime > 0, let channel, channel.unread <= 0 else { return false }
        return (channel.last_view_at ?? 0) >= message.postTime
    }

    /// One Dock bounce, only while the reader is in another app.
    private func bounceDockIcon() {
        guard !applicationIsActive() else { return }
        if let attentionOverride { attentionOverride() }
        else if submitOverride == nil { NSApp?.requestUserAttention(.informationalRequest) }
    }

    private func removeRequests(_ identifiers: [String]) {
        guard !identifiers.isEmpty else { return }
        if let removeOverride { removeOverride(identifiers); return }
        guard let center = initializedCenter else { return }
        center.removeDeliveredNotifications(withIdentifiers: identifiers)
        center.removePendingNotificationRequests(withIdentifiers: identifiers)
    }

    func updateBadge(_ count: Int) {
        badgeCount = max(0, count)
        // AppKit's label and notification-service badge share this authoritative
        // unread count. Individual notifications must not capture a badge value.
        // A headless preview check has no application or Dock presentation.
        guard let app = NSApp else { return }
        app.dockTile.badgeLabel = badgeCount > 0 ? (badgeCount > 999 ? "999+" : String(badgeCount)) : nil
        app.dockTile.display()
        guard badgeTask == nil else { return }
        badgeTask = Task { [weak self] in
            guard let self else { return }
            defer { badgeTask = nil }
            var submitted: Int
            repeat {
                submitted = badgeCount
                do {
                    try await center.setBadgeCount(submitted)
                    let settings = await center.notificationSettings()
                    badgeLog.notice("Unread badge: \(submitted, privacy: .public), permission: \(settings.badgeSetting.rawValue, privacy: .public)")
                } catch {
                    badgeLog.error("Badge update failed, code: \((error as NSError).code, privacy: .public)")
                    break
                }
            } while submitted != badgeCount
        }
    }

    func deliver(_ message: ChatNotificationMessage, image: Data? = nil) {
        guard enabled else {
            deliveryLog.notice("Notification not submitted: local alerts disabled")
            return
        }
        guard !isWithdrawn(message) else { return }
        guard let ticket = deliverySession.reserve(postID: message.postID) else {
            deliveryLog.notice("Notification not submitted: account inactive or event already reserved")
            return
        }
        let content = UNMutableNotificationContent()
        // nil leaves the badge unchanged. Delivery may finish after a newer
        // unread update, so a captured count here could restore stale state.
        content.title = message.title
        content.body = message.body
        // One group for each conversation in Notification Center.
        content.threadIdentifier = "\(ticket.scope):\(message.channelID)"
        if message.sound { content.sound = .default }
        if message.allowsReply { content.categoryIdentifier = Self.replyCategory }
        content.userInfo = ["nativeChannelID": String(message.channelID), "nativePostID": String(message.postID),
                            "nativeThreadID": message.threadID.map(String.init) ?? "", "nativeAccountScope": ticket.scope,
                            "nativePostTime": String(message.postTime), "nativeEncrypted": message.encrypted ? "1" : "0", "nativeDeliveryEpoch": ticket.epoch.uuidString]
        let imageFile = image.flatMap(NativeNotificationImage.write)
        if let imageFile, let attachment = try? UNNotificationAttachment(identifier: "image", url: imageFile) { content.attachments = [attachment] }
        let request = UNNotificationRequest(identifier: ticket.identifier, content: content, trigger: nil)
        Task { [weak self] in
            defer { if let imageFile { try? FileManager.default.removeItem(at: imageFile.deletingLastPathComponent()) } }
            guard let self else { return }
            guard deliverySession.isCurrent(ticket) else { return }
            do {
                if let submitOverride { try await submitOverride(request) }
                else { try await center.add(request) }
                guard deliverySession.complete(ticket), !isWithdrawn(message) else { removeRequests([request.identifier]); return }
                deliveryLog.notice("Notification accepted by macOS")
                if isBlocked { await refreshPermission() }
                bounceDockIcon()
                onDelivery?(.accepted)
            } catch {
                // Avoid logging message contents, credentials or server responses.
                guard deliverySession.isCurrent(ticket) else { return }
                deliverySession.fail(ticket)
                deliveryLog.error("Notification rejected by macOS; code=\((error as NSError).code, privacy: .public)")
                onDelivery?(.rejected((error as NSError).code))
                await refreshPermission()
            }
        }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                           withCompletionHandler completionHandler: @escaping @Sendable (UNNotificationPresentationOptions) -> Void) {
        Task { @MainActor in
            if notification.request.identifier.hasPrefix("native-api:") {
                completionHandler(deliverySession.canPresent(userInfo: notification.request.content.userInfo) ? [.banner, .list, .sound, .badge] : [])
            }
            else if let previousDelegate, previousDelegate.responds(to: #selector(UNUserNotificationCenterDelegate.userNotificationCenter(_:willPresent:withCompletionHandler:))) {
                previousDelegate.userNotificationCenter?(center, willPresent: notification, withCompletionHandler: completionHandler)
            } else { completionHandler([]) }
        }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                           withCompletionHandler completionHandler: @escaping @Sendable () -> Void) {
        Task { @MainActor in
            if response.notification.request.identifier.hasPrefix("native-api:") {
                respond(action: response.actionIdentifier, text: (response as? UNTextInputNotificationResponse)?.userText,
                        userInfo: response.notification.request.content.userInfo)
                completionHandler()
            } else if let previousDelegate, previousDelegate.responds(to: #selector(UNUserNotificationCenterDelegate.userNotificationCenter(_:didReceive:withCompletionHandler:))) {
                previousDelegate.userNotificationCenter?(center, didReceive: response, withCompletionHandler: completionHandler)
            } else { completionHandler() }
        }
    }
}
