import SwiftUI

struct NativeNotificationSettingsView:View {
    @ObservedObject var model:NativeChatPreviewModel
    @StateObject private var setting = NativeAccountSetting<ChatNotificationSettingsSnapshot,ChatNotificationSettingsDraft> { .init($0.settings) }
    @State private var localBusy = false
    var body:some View {
        VStack(alignment:.leading,spacing:20) {
            NativeSettingsSection("On this Mac") {
                HStack(alignment:.center,spacing:14) {
                    VStack(alignment:.leading,spacing:5) {
                        if model.notificationsBlocked {
                            Label("macOS is blocking notifications",systemImage:"exclamationmark.triangle.fill").font(.nativeHeading).foregroundColor(NativeChatColors.warning)
                        } else {
                            Text(model.notificationsEnabled ? "Notifications enabled" : "Notifications are off in Chat Native").font(.nativeHeading)
                        }
                        Text(model.notificationsBlocked ? "Allow notifications for Chat Native in System Settings. They start again by themselves." : "macOS controls banners, sounds, badges and Focus restrictions.").font(.nativeDetail).foregroundColor(NativeChatColors.muted).fixedSize(horizontal:false,vertical:true)
                    }
                    Spacer(minLength:8)
                    if localBusy { ProgressView().controlSize(.small) }
                    if model.notificationsBlocked {
                        VStack(alignment:.trailing,spacing:8) {
                            Button("Open System Settings") { NativeNotificationPermission.openSystemSettings() }.buttonStyle(NativeSendButtonStyle())
                            localToggle.buttonStyle(NativeToolbarButtonStyle())
                        }
                    } else { localToggle.buttonStyle(NativeSendButtonStyle()) }
                }
                if !model.notificationsEnabled && model.notificationHasStatusNotice {
                    Text(model.notificationStatus).font(.nativeDetail).foregroundColor(NativeChatColors.muted).fixedSize(horizontal:false,vertical:true)
                }
            }
            if let original = setting.snapshot,let draft = setting.value {
                NativeSettingsSection("Alerts") {
                    NativeSettingsSwitch("Show message text",isOn:binding(\.showMessage,draft))
                    NativeSettingsSwitch("Play a sound",isOn:Binding(get:{ !draft.mute },set:{ update(\.mute,!$0) }))
                    NativeSettingsSwitch("Keep my phone quiet while I use Chat on a computer",isOn:binding(\.pausesMobileWhileActive,draft))
                    NativeSettingsNote("Your phone gets notifications again after three minutes without activity.")
                }
                NativeSettingsSection("Pause") {
                    TimelineView(.periodic(from:.now,by:1)) { context in pause(original,now:context.date) }
                }
                NativeSettingsSection("Quiet hours") {
                    NativeSettingsSwitch("Pause notifications every day",isOn:binding(\.scheduleEnabled,draft)).disabled(original.timeZone == nil)
                    if draft.scheduleEnabled {
                        time("From",\.start,draft);time("Until",\.end,draft)
                        if let error = Self.problem(original,draft) { Text(error).font(.nativeDetail).foregroundColor(NativeChatColors.warning).fixedSize(horizontal:false,vertical:true) }
                    }
                    if let zone = original.timeZone { NativeSettingsNote(verbatim:NativeLocalizedStrings.object("In your account’s time zone, %@.",zone.identifier)) }
                    else { NativeSettingsNote("Your account time zone is unavailable. Refresh after reconnecting.") }
                }
            }
            if model.connected { NativeAccountSettingStatus(setting:setting) }
        }
        .onAppear {
            Task { await model.refreshNotificationPermission() }
            guard model.connected else { return }
            setting.start(load:model.loadNotificationSettings,save:{ try await model.saveNotificationSettings(original:$0,draft:$1) },accepts:{ Self.problem($0,$1) == nil })
        }
        .onDisappear { setting.stop() }
    }
    private var localToggle:some View {
        Button(model.notificationsEnabled ? "Turn off" : "Enable notifications") {
            localBusy = true
            Task { @MainActor in await model.toggleNotifications();localBusy = false }
        }.disabled(localBusy || !model.connected)
    }
    private func update<T>(_ key:WritableKeyPath<ChatNotificationSettingsDraft,T>,_ new:T) {
        guard var draft = setting.value else { return };draft[keyPath:key] = new;setting.set(draft)
    }
    private func binding<T>(_ key:WritableKeyPath<ChatNotificationSettingsDraft,T>,_ draft:ChatNotificationSettingsDraft)->Binding<T> { Binding(get:{ draft[keyPath:key] },set:{ update(key,$0) }) }
    private func time(_ title:String,_ key:WritableKeyPath<ChatNotificationSettingsDraft,Int>,_ draft:ChatNotificationSettingsDraft)->some View {
        NativeSettingsMenu(title,selection:binding(key,draft),
            choices:Set(stride(from:0,to:86400,by:1800)).union([draft[keyPath:key]]).sorted().map { ($0,model.formattedTimeOfDay($0)) })
    }
    @ViewBuilder private func pause(_ original:ChatNotificationSettingsSnapshot,now:Date)->some View {
        let paused = Double(original.settings.snooze) > original.clock.date(now:now).timeIntervalSince1970*1000
        HStack(spacing:12) {
            Text(paused ? NativeLocalizedStrings.object("Paused until %@",model.formattedDate(Date(timeIntervalSince1970:Double(original.settings.snooze)/1000),zone:original.timeZone ?? .current)) : NativeLocalizedStrings.text("Pause notifications for a while")).font(.nativeInterface)
            Spacer(minLength:0)
            if paused { Button("Resume now") { change(minutes:0) }.buttonStyle(NativeDialogButtonStyle()) }
            else {
                Menu("Pause for…") { ForEach(NativeSnoozeState.menuMinutes,id:\.self) { minutes in Button { change(minutes:minutes) } label:{ Text(verbatim:NativeChatPreviewModel.snoozeDuration(minutes)) } } }.fixedSize()
            }
        }.disabled(setting.busy)
    }
    private func change(minutes:Int) { setting.perform { try await model.setNotificationSnooze(minutes:minutes,original:$0) } }
    private static func problem(_ original:ChatNotificationSettingsSnapshot,_ draft:ChatNotificationSettingsDraft)->String? { do { _ = try draft.patch(from:original.settings);return nil } catch { return error.localizedDescription } }
}
