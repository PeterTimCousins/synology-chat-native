import AppKit
import SwiftUI
import ImageIO

@MainActor final class NativeAvatarStore:ObservableObject {
    @Published private(set) var revision = 0
    @Published private(set) var retries = 0
    private(set) var epoch = UUID()
    private var api:ChatAPIClient?
    private let images = NSCache<NSString,NSImage>()
    private let failures = NSCache<NSString,NSNumber>()
    private var tasks:[String:Task<Void,Never>] = [:]
    init() { images.countLimit = 128;images.totalCostLimit = 24*1024*1024;failures.countLimit = 256 }
    func attach(_ client:ChatAPIClient?) {
        epoch = UUID();tasks.values.forEach { $0.cancel() };tasks = [:];images.removeAllObjects();failures.removeAllObjects();api = client;revision += 1
    }
    func key(_ user:ChatUser?,size:ChatAvatarSize) -> String? {
        guard let user,user.user_id > 0,user.isAvailable else { return nil }
        let version = user.avatar_version ?? 0
        guard version >= 0,version <= 9007199254740991,version > 0 || user.app_id?.isEmpty == false else { return nil }
        return "\(epoch):\(user.user_id):\(version):\(user.app_id ?? ""):\(size.rawValue)"
    }
    func image(_ user:ChatUser?,size:ChatAvatarSize) -> NSImage? { key(user,size:size).flatMap { images.object(forKey:$0 as NSString) } }
    func failed(_ user:ChatUser?,size:ChatAvatarSize) -> Bool { key(user,size:size).map { failures.object(forKey:$0 as NSString) != nil } ?? false }
    func load(_ user:ChatUser?,size:ChatAvatarSize,retry:Bool = false) {
        guard let user,let key = key(user,size:size),let api else { return }
        if retry { failures.removeObject(forKey:key as NSString) }
        guard tasks[key] == nil,images.object(forKey:key as NSString) == nil,failures.object(forKey:key as NSString) == nil else { return }
        let expected = epoch
        tasks[key] = Task { [weak self] in
            defer { if self?.epoch == expected { self?.tasks[key] = nil } }
            do {
                let data = try await api.avatarData(userID:user.user_id,size:size,version:user.avatar_version ?? 0)
                try Task.checkCancellation();guard let self,self.epoch == expected else { return }
                guard let image = Self.decode(data,maximumPixelSize:size == .large ? 512 : 96) else { throw ChatAPIError.invalidResponse }
                self.images.setObject(image,forKey:key as NSString,cost:Int(image.size.width*image.size.height*4));self.revision += 1
            } catch is CancellationError { }
            catch { if let self,self.epoch == expected,!Task.isCancelled { self.failures.setObject(true,forKey:key as NSString);self.revision += 1 } }
        }
    }
    /// A picture that failed during an outage is asked for again once the connection is back.
    func retryFailures() { failures.removeAllObjects();retries += 1 }
    func waitForLoads() async { for task in tasks.values { await task.value } }
    static func decode(_ data:Data,maximumPixelSize:Int) -> NSImage? {
        guard data.count <= 2*1024*1024,let source = CGImageSourceCreateWithData(data as CFData,[kCGImageSourceShouldCache:false] as CFDictionary),
              let type = CGImageSourceGetType(source) as String?,["public.png","public.jpeg","com.compuserve.gif","org.webmproject.webp"].contains(type),
              let properties = CGImageSourceCopyPropertiesAtIndex(source,0,nil) as? [CFString:Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0,height > 0,width <= 4096,height <= 4096,width*height <= 16*1024*1024 else { return nil }
        return NativeImagePreview.decode(data,maximumPixelSize:maximumPixelSize)
    }
}

struct NativeUserAvatar:View {
    @ObservedObject var avatars:NativeAvatarStore
    let user:ChatUser?
    let name:String
    var size:CGFloat = 32
    var resolution:ChatAvatarSize = .small
    var presence:ChatPresence? = nil
    /// The cache may drop a picture that is still on screen.
    @State private var held:(key:String,image:NSImage)?
    private func hold() {
        guard let key = avatars.key(user,size:resolution),held?.key != key,let image = avatars.image(user,size:resolution) else { return }
        held = (key,image)
    }
    var body:some View {
        let key = avatars.key(user,size:resolution)
        ZStack {
            NativeChatAvatar(name:name,size:size,hexColor:user?.user_props?.avatar_color)
            if let image = avatars.image(user,size:resolution) ?? (held?.key == key ? held?.image : nil) { Image(nsImage:image).resizable().interpolation(.high).scaledToFill().frame(width:size,height:size).clipped() }
        }.frame(width:size,height:size).clipShape(RoundedRectangle(cornerRadius:size*0.23))
            .modifier(NativePresenceBadge(presence:presence,avatarSize:size)).accessibilityHidden(true)
            .task(id:(key ?? "") + ":\(avatars.retries)") { hold();if key == nil || held?.key != key { avatars.load(user,size:resolution) } }
            .onChange(of:avatars.revision) { _ in hold() }
    }
}

struct NativeUserIdentity:View {
    @ObservedObject var model:NativeChatPreviewModel
    let userID:Int64
    var size:CGFloat = 32
    var showsName = false
    var showsAvatar = true
    var showsPresence = false
    @State private var showing = false
    private var user:ChatUser? { model.directoryUser(userID) }
    private var presence:ChatPresence? { showsPresence ? user?.presence : nil }
    var body:some View {
        Button { showing = true } label: {
            HStack(spacing:10) {
                if showsAvatar { NativeUserAvatar(avatars:model.avatars,user:user,name:model.names[userID] ?? "User \(userID)",size:size,presence:presence) }
                if showsName { NativeAuthorName(model:model,userID:userID).font(.system(size:NativeChatMetrics.reading,weight:.semibold)) }
            }.contentShape(Rectangle())
        }.buttonStyle(.plain).disabled(user?.canViewProfile != true || !model.connected)
            .accessibilityLabel("View profile for " + (showsName ? model.authorLabel(userID) : model.names[userID] ?? "User \(userID)") + (presence.map { ", " + $0.label } ?? ""))
            .modifier(NativeUserProfilePresentation(model: model, userID: userID, showing: $showing))
            .onChange(of:model.connected) { if !$0 { showing = false } }
            .onChange(of:model.accountGeneration) { _ in showing = false }
            .onDisappear { showing = false }
    }
}

struct NativeGroupConversationTitle: View {
    @ObservedObject var model: NativeChatPreviewModel
    let channel: ChatChannel
    let members: [ChatUser]
    let subtitle: String
    @State private var profileID: Int64?
    private func open(_ user: ChatUser) {
        guard model.selection == channel.id,
              model.groupConversationTitleUsers.contains(where: { $0.user_id == user.user_id && $0.canViewProfile }) else { return }
        profileID = user.user_id
    }

    private func titleNames(visibleCount: Int, truncate: Bool = false) -> some View {
        HStack(spacing: 0) {
            ForEach(members.prefix(visibleCount), id: \.user_id) { user in
                if user.user_id != members.first?.user_id { Text(verbatim: ", ").accessibilityHidden(true) }
                if user.canViewProfile {
                    Button { open(user) } label: { Text(verbatim: model.displayName(user)).lineLimit(1) }
                        .buttonStyle(.plain)
                        .accessibilityLabel(NativeLocalizedStrings.object("View profile for %@", model.nameFormat.fullDisplay(user)))
                } else {
                    Text(verbatim: model.displayName(user)).lineLimit(1).italic().foregroundColor(NativeChatColors.muted)
                }
            }
            if visibleCount < members.count {
                Menu {
                    ForEach(members.dropFirst(visibleCount), id: \.user_id) { user in
                        Button { open(user) } label: { Text(verbatim: model.nameFormat.fullDisplay(user)) }
                            .disabled(!user.canViewProfile)
                    }
                } label: {
                    Label("More conversation members", systemImage: "ellipsis.circle")
                        .labelStyle(.iconOnly)
                }
                .menuStyle(.borderlessButton).tint(NativeChatColors.muted).menuIndicator(.hidden).fixedSize().frame(width: 28, height: 24)
                .accessibilityLabel("More conversation members").help("More conversation members")
            }
        }.fixedSize(horizontal: !truncate, vertical: true)
    }

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: channel.encrypted ? "lock.shield" : "bubble.left.and.bubble.right")
                .font(.system(size: 17, weight: .medium)).foregroundColor(NativeChatColors.muted)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    ViewThatFits(in: .horizontal) {
                        titleNames(visibleCount: members.count)
                        if members.count > 2 { titleNames(visibleCount: 2) }
                        titleNames(visibleCount: 1, truncate: true)
                    }
                    if channel.is_star == true {
                        Image(systemName: "star.fill").font(.system(size: 11)).foregroundColor(NativeChatColors.muted).accessibilityLabel("Starred")
                    }
                }.font(.system(size: NativeChatMetrics.title, weight: .semibold)).foregroundColor(NativeChatColors.text)
                NativePurposeText(text: ChatPurposeLinks.singleLine(subtitle)).font(.system(size: 11)).foregroundColor(NativeChatColors.muted).lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .modifier(NativeUserProfilePresentation(model: model, userID: profileID ?? 0,
            showing: Binding(get: { profileID != nil }, set: { if !$0 { profileID = nil } })))
        .onChange(of: members.filter(\.canViewProfile).map(\.user_id)) { ids in
            if let profileID, !ids.contains(profileID) { self.profileID = nil }
        }
        .onChange(of: model.accountGeneration) { _ in profileID = nil }
        .onChange(of: model.profileConversationRoute) { _ in profileID = nil }
    }
}

struct NativeUserProfilePresentation: ViewModifier {
    @ObservedObject var model: NativeChatPreviewModel
    let userID: Int64
    @Binding var showing: Bool
    @State private var editing = false

    func body(content: Content) -> some View {
        content
            .popover(isPresented: $showing) {
                NativeUserProfileView(model: model, userID: userID) {
                    guard model.connected, model.userID == userID else { return }
                    showing = false
                    editing = true
                }
            }
            .sheet(isPresented: $editing) { NativeProfileEditorView(model: model) }
    }
}

struct NativeUserProfileView:View {
    @ObservedObject var model:NativeChatPreviewModel
    let userID:Int64
    let editOwnProfile: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var refreshing = false
    @State private var failure:String?
    @State private var task:Task<Void,Never>?
    private var user:ChatUser? { model.directoryUser(userID) }
    var body:some View {
        VStack(alignment:.leading,spacing:16) {
            if let user {
                HStack(alignment:.top) {
                    NativeUserAvatar(avatars:model.avatars,user:user,name:model.displayName(user),size:96,resolution:.large)
                    Spacer()
                    Button { refresh() } label: { Image(systemName:"arrow.clockwise") }.accessibilityLabel("Refresh profile").disabled(refreshing)
                    Button { dismiss() } label: { Image(systemName:"xmark") }.accessibilityLabel("Close profile")
                }.buttonStyle(NativeToolbarButtonStyle())
                VStack(alignment:.leading,spacing:5) {
                    let names = model.nameFormat.profileNames(user)
                    Text(verbatim: names.primary).font(.nativeTitle).textSelection(.enabled)
                    if let secondary = names.secondary {
                        Text(verbatim: secondary).foregroundColor(NativeChatColors.muted).textSelection(.enabled)
                    }
                    if let presence = user.presence {
                        HStack(spacing:6) { NativePresenceDot(presence:presence,size:8);Text(verbatim:presence.label.localizedCapitalized) }
                            .font(.nativeDetail).foregroundColor(NativeChatColors.muted).accessibilityElement(children:.combine)
                    }
                    if user.human_type == "guest" { Text("Guest").font(.nativeDetail).foregroundColor(NativeChatColors.muted) }
                }
                Divider().overlay(NativeChatColors.separator)
                if let email = user.user_props?.email,!email.isEmpty { Label { Text(email).textSelection(.enabled) } icon: { Image(systemName:"envelope") }.font(.nativeInterface) }
                if let timezone = user.profileTimeZone {
                    TimelineView(.periodic(from:Date(),by:60)) { context in
                        Label { Text(model.formattedDate(context.date,timeOnly:true,zone:timezone)+" local time").font(.nativeInterface) } icon: { Image(systemName:"clock") }
                    }
                    Text(timezone.identifier).font(.nativeDetail).foregroundColor(NativeChatColors.muted)
                }
                if let description = user.user_props?.description,!description.isEmpty {
                    ScrollView { Text(description).textSelection(.enabled).frame(maxWidth:.infinity,alignment:.leading) }.frame(maxHeight:130)
                }
                NativeAvatarRetry(avatars:model.avatars,user:user)
                if user.user_id == model.userID {
                    Button("Edit profile", action: editOwnProfile).buttonStyle(NativeSendButtonStyle())
                } else if model.canContactFromProfile(user) {
                    Button("Message") {
                        refreshing = true
                        task = Task { @MainActor in
                            defer { refreshing = false }
                            do { try await model.openProfileConversation(userID:userID);try Task.checkCancellation();dismiss() }
                            catch is CancellationError { }
                            catch { failure = (error as? ChatTransferError)?.errorDescription ?? NativeLocalizedStrings.text("Could not verify this conversation. Refresh before trying again.") }
                        }
                    }.buttonStyle(NativeSendButtonStyle()).disabled(refreshing || !model.canInteract || model.isEditingMessage)
                }
            } else { Text("This profile is no longer available.").foregroundColor(NativeChatColors.muted) }
            if let failure { Text(failure).font(.nativeDetail).foregroundColor(NativeChatColors.warning) }
        }.padding(20).frame(width:340,alignment:.leading).foregroundColor(NativeChatColors.text).background(NativeChatColors.canvas).nativeChatAppearance().tint(NativeChatColors.accent)
            .task { refresh() }
            .onDisappear { task?.cancel() }
            .onChange(of:model.connected) { if !$0 { dismiss() } }
            .onChange(of:model.accountGeneration) { _ in dismiss() }
            .onChange(of:user?.canViewProfile) { if $0 != true { dismiss() } }
    }
    private func refresh() {
        task?.cancel();refreshing = true;failure = nil
        task = Task { @MainActor in
            defer { refreshing = false }
            do {
                if userID != model.userID, user?.canStartConversation == true {
                    await model.refreshChannelPermissions()
                    try Task.checkCancellation()
                }
                try await model.refreshUserProfiles()
                try Task.checkCancellation()
            }
            catch is CancellationError { }
            catch { failure = "Could not refresh this profile. Showing the last loaded details." }
        }
    }
}

private struct NativeAvatarRetry:View {
    @ObservedObject var avatars:NativeAvatarStore
    let user:ChatUser
    var body:some View { if avatars.failed(user,size:.large) { Button("Retry profile image") { avatars.load(user,size:.large,retry:true) }.font(.nativeDetail).buttonStyle(NativeToolbarButtonStyle()) } }
}
