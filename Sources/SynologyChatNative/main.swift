import AppKit
import Foundation

#if DEBUG
if let index = CommandLine.arguments.firstIndex(of:"--native-virtual-thread-editor-render") {
    guard CommandLine.arguments.indices.contains(index+1) else { exit(2) }
    let directory = URL(fileURLWithPath:CommandLine.arguments[index+1],isDirectory:true)
    guard !FileManager.default.fileExists(atPath:directory.path) else { exit(2) }
    DispatchQueue.global().asyncAfter(deadline:.now()+25) { exit(2) }
    let application = NSApplication.shared;application.setActivationPolicy(.prohibited)
    Task { @MainActor in exit(await NativeRichThreadChecks.renderVirtualThreadEditor(to:directory) ? 0 : 1) };application.run();exit(1)
}
if let index = CommandLine.arguments.firstIndex(of:"--native-virtual-main-composer-render") {
    guard CommandLine.arguments.indices.contains(index+1) else { exit(2) }
    let directory = URL(fileURLWithPath:CommandLine.arguments[index+1],isDirectory:true)
    guard !FileManager.default.fileExists(atPath:directory.path) else { exit(2) }
    DispatchQueue.global().asyncAfter(deadline:.now()+25) { exit(2) }
    let application = NSApplication.shared;application.setActivationPolicy(.prohibited)
    Task { @MainActor in exit(await NativeRichThreadChecks.renderVirtualMainComposer(to:directory) ? 0 : 1) };application.run();exit(1)
}
if let index = CommandLine.arguments.firstIndex(where:{ ["--native-virtual-thread-viewport-render","--native-virtual-thread-resize-render","--native-virtual-thread-async-render","--native-virtual-thread-composer-render"].contains($0) }) {
    guard CommandLine.arguments.indices.contains(index+1) else { exit(2) }
    let directory = URL(fileURLWithPath:CommandLine.arguments[index+1],isDirectory:true)
    guard !FileManager.default.fileExists(atPath:directory.path) else { exit(2) }
    DispatchQueue.global().asyncAfter(deadline:.now()+25) { exit(2) }
    let application = NSApplication.shared;application.setActivationPolicy(.prohibited)
    let flag = CommandLine.arguments[index]
    let probe:NativeRichThreadChecks.VirtualViewportProbe
    switch flag {
    case "--native-virtual-thread-resize-render":probe = .resize
    case "--native-virtual-thread-async-render":probe = .asyncImage
    case "--native-virtual-thread-composer-render":probe = .composer
    default:probe = .none
    }
    Task { @MainActor in exit(await NativeRichThreadChecks.renderVirtualViewport(to:directory,probe:probe) ? 0 : 1) };application.run();exit(1)
}
if let index = CommandLine.arguments.firstIndex(where:{ ["--native-virtual-rich-actions-render", "--native-virtual-reaction-input-render", "--native-virtual-reaction-accessibility-render"].contains($0) }) {
    guard CommandLine.arguments.indices.contains(index+1) else { exit(2) }
    let directory = URL(fileURLWithPath:CommandLine.arguments[index+1],isDirectory:true)
    guard !FileManager.default.fileExists(atPath:directory.path) else { exit(2) }
    DispatchQueue.global().asyncAfter(deadline:.now()+25) { exit(2) }
    let application = NSApplication.shared;application.setActivationPolicy(.prohibited)
    let input: NativeVirtualTimelineRichActionChecks.Input
    switch CommandLine.arguments[index] {
    case "--native-virtual-reaction-input-render": input = .mouse
    case "--native-virtual-reaction-accessibility-render": input = .accessibility
    default: input = .inspect
    }
    Task { @MainActor in exit(await NativeVirtualTimelineRichActionChecks.render(to:directory,input:input) ? 0 : 1) };application.run();exit(1)
}
if let index = CommandLine.arguments.firstIndex(of:"--native-virtual-actions-render") {
    guard CommandLine.arguments.indices.contains(index+1) else { exit(2) }
    let directory = URL(fileURLWithPath:CommandLine.arguments[index+1],isDirectory:true)
    guard !FileManager.default.fileExists(atPath:directory.path) else { exit(2) }
    DispatchQueue.global().asyncAfter(deadline:.now()+25) { exit(2) }
    let application = NSApplication.shared;application.setActivationPolicy(.prohibited)
    Task { @MainActor in exit(await NativeVirtualTimelineActionChecks.render(to:directory) ? 0 : 1) };application.run();exit(1)
}
if let index = CommandLine.arguments.firstIndex(where:{ $0 == "--native-table-exact-editor-render" || $0 == "--native-table-exact-editor-closed-event-render" || $0 == "--native-virtual-exact-editor-render" }) {
    guard CommandLine.arguments.indices.contains(index+1) else { exit(2) }
    let directory = URL(fileURLWithPath:CommandLine.arguments[index+1],isDirectory:true)
    guard !FileManager.default.fileExists(atPath:directory.path) else { exit(2) }
    DispatchQueue.global().asyncAfter(deadline:.now()+25) { exit(2) }
    let application = NSApplication.shared;application.setActivationPolicy(.prohibited)
    let closeTypingEvent = CommandLine.arguments[index] == "--native-table-exact-editor-closed-event-render"
    let useVirtual = CommandLine.arguments[index] == "--native-virtual-exact-editor-render"
    Task { @MainActor in exit(await NativeTableEditorProcessChecks.render(to:directory,closeTypingEvent:closeTypingEvent,useVirtual:useVirtual) ? 0 : 1) };application.run();exit(1)
}
for (flag,probe) in [("--native-table-cache-ownership-render",NativeRichHistoryChecks.TableProbe.cache),("--native-table-anchor-ownership-render",NativeRichHistoryChecks.TableProbe.anchor),("--native-table-editor-ownership-render",NativeRichHistoryChecks.TableProbe.editor),("--native-table-editor-micro-render",NativeRichHistoryChecks.TableProbe.editorMicro),("--native-virtual-cache-ownership-render",NativeRichHistoryChecks.TableProbe.cache),("--native-virtual-anchor-ownership-render",NativeRichHistoryChecks.TableProbe.anchor),("--native-virtual-editor-ownership-render",NativeRichHistoryChecks.TableProbe.editor),("--native-virtual-editor-micro-render",NativeRichHistoryChecks.TableProbe.editorMicro)] {
    if let index = CommandLine.arguments.firstIndex(of:flag) {
        guard CommandLine.arguments.indices.contains(index+1) else { exit(2) }
        let directory = URL(fileURLWithPath:CommandLine.arguments[index+1],isDirectory:true)
        guard !FileManager.default.fileExists(atPath:directory.path) else { exit(2) }
        DispatchQueue.global().asyncAfter(deadline:.now()+25) { exit(2) }
        let application = NSApplication.shared;application.setActivationPolicy(.prohibited)
        let useVirtual = flag.hasPrefix("--native-virtual-")
        Task { @MainActor in exit(await NativeRichHistoryChecks.renderPaged(to:directory,navigation:.anchors,useNativeTable:!useVirtual,useNativeVirtual:useVirtual,probe:probe) ? 0 : 1) };application.run();exit(1)
    }
}
for (flag,mode) in [("--native-table-paged-history-render",NativeRichHistoryChecks.PagedNavigation.directClip),("--native-table-resized-history-render",NativeRichHistoryChecks.PagedNavigation.resizing),("--native-table-anchored-history-render",NativeRichHistoryChecks.PagedNavigation.anchors),("--native-table-sequential-history-render",NativeRichHistoryChecks.PagedNavigation.sequential),("--native-virtual-paged-history-render",NativeRichHistoryChecks.PagedNavigation.directClip),("--native-virtual-resized-history-render",NativeRichHistoryChecks.PagedNavigation.resizing),("--native-virtual-anchored-history-render",NativeRichHistoryChecks.PagedNavigation.anchors),("--native-virtual-sequential-history-render",NativeRichHistoryChecks.PagedNavigation.sequential)] {
    if let index = CommandLine.arguments.firstIndex(of:flag) {
        guard CommandLine.arguments.indices.contains(index+1) else { exit(2) }
        let directory = URL(fileURLWithPath:CommandLine.arguments[index+1],isDirectory:true)
        guard !FileManager.default.fileExists(atPath:directory.path) else { exit(2) }
        DispatchQueue.global().asyncAfter(deadline:.now()+25) { exit(2) }
        let application = NSApplication.shared;application.setActivationPolicy(.prohibited)
        let useVirtual = flag.hasPrefix("--native-virtual-")
        Task { @MainActor in exit(await NativeRichHistoryChecks.renderPaged(to:directory,navigation:mode,useNativeTable:!useVirtual,useNativeVirtual:useVirtual) ? 0 : 1) };application.run();exit(1)
    }
}
if let index = CommandLine.arguments.firstIndex(of:"--native-rich-composer-render") {
    guard CommandLine.arguments.indices.contains(index+1) else { exit(2) }
    let directory = URL(fileURLWithPath:CommandLine.arguments[index+1],isDirectory:true)
    guard !FileManager.default.fileExists(atPath:directory.path) else { exit(2) }
    DispatchQueue.global().asyncAfter(deadline:.now()+25) { exit(2) }
    let application = NSApplication.shared;application.setActivationPolicy(.prohibited)
    Task { @MainActor in exit(await NativeRichThreadChecks.render(to:directory,inThread:false) ? 0 : 1) };application.run();exit(1)
}
if let index = CommandLine.arguments.firstIndex(of:"--native-rich-thread-render") {
    guard CommandLine.arguments.indices.contains(index+1) else { exit(2) }
    let directory = URL(fileURLWithPath:CommandLine.arguments[index+1],isDirectory:true)
    guard !FileManager.default.fileExists(atPath:directory.path) else { exit(2) }
    DispatchQueue.global().asyncAfter(deadline:.now()+25) { exit(2) }
    let application = NSApplication.shared;application.setActivationPolicy(.prohibited)
    Task { @MainActor in exit(await NativeRichThreadChecks.render(to:directory) ? 0 : 1) };application.run();exit(1)
}

for (flag,mode) in [("--native-resized-rich-history-render",NativeRichHistoryChecks.PagedNavigation.resizing),("--native-anchored-rich-history-render",NativeRichHistoryChecks.PagedNavigation.anchors),("--native-sequential-rich-history-render",NativeRichHistoryChecks.PagedNavigation.sequential)] {
    if let index = CommandLine.arguments.firstIndex(of:flag) {
        guard CommandLine.arguments.indices.contains(index+1) else { exit(2) }
        let directory = URL(fileURLWithPath:CommandLine.arguments[index+1],isDirectory:true)
        guard !FileManager.default.fileExists(atPath:directory.path) else { exit(2) }
        DispatchQueue.global().asyncAfter(deadline:.now()+25) { exit(2) }
        let application = NSApplication.shared;application.setActivationPolicy(.prohibited)
        Task { @MainActor in exit(await NativeRichHistoryChecks.renderPaged(to:directory,navigation:mode) ? 0 : 1) };application.run();exit(1)
    }
}
if let index = CommandLine.arguments.firstIndex(of:"--native-paged-rich-history-render") {
    guard CommandLine.arguments.indices.contains(index+1) else { exit(2) }
    let directory = URL(fileURLWithPath:CommandLine.arguments[index+1],isDirectory:true)
    guard !FileManager.default.fileExists(atPath:directory.path) else { exit(2) }
    DispatchQueue.global().asyncAfter(deadline:.now()+25) { exit(2) }
    let application = NSApplication.shared;application.setActivationPolicy(.prohibited)
    Task { @MainActor in exit(await NativeRichHistoryChecks.renderPaged(to:directory) ? 0 : 1) };application.run();exit(1)
}
if let index = CommandLine.arguments.firstIndex(of:"--native-rich-history-render") {
    guard CommandLine.arguments.indices.contains(index+1) else { exit(2) }
    let directory = URL(fileURLWithPath:CommandLine.arguments[index+1],isDirectory:true)
    guard !FileManager.default.fileExists(atPath:directory.path) else { exit(2) }
    DispatchQueue.global().asyncAfter(deadline:.now()+25) { exit(2) }
    let application = NSApplication.shared;application.setActivationPolicy(.prohibited)
    Task { @MainActor in exit(await NativeRichHistoryChecks.render(to:directory) ? 0 : 1) };application.run();exit(1)
}
if let index = CommandLine.arguments.firstIndex(of:"--native-held-history-render") {
    guard CommandLine.arguments.indices.contains(index+1) else { exit(2) }
    let directory = URL(fileURLWithPath:CommandLine.arguments[index+1],isDirectory:true)
    guard !FileManager.default.fileExists(atPath:directory.path) else { exit(2) }
    DispatchQueue.global().asyncAfter(deadline:.now()+25) { exit(2) }
    let application = NSApplication.shared;application.setActivationPolicy(.prohibited)
    Task { @MainActor in exit(await NativeTimelineChecks.renderHeldReload(to:directory) ? 0 : 1) };application.run();exit(1)
}
if let index = CommandLine.arguments.firstIndex(of:"--native-localization-bundle-probe") {
    guard CommandLine.arguments.indices.contains(index+1) else { exit(2) }
    exit(NativeLocalizationBundleProbe.run(output:URL(fileURLWithPath:CommandLine.arguments[index+1])) ? 0 : 1)
}
if let index = CommandLine.arguments.firstIndex(of:"--native-language-launch-probe") {
    guard CommandLine.arguments.indices.contains(index+1) else { exit(2) }
    let succeeded = MainActor.assumeIsolated { NativeInterfaceLanguageLaunchProbe.run(output:URL(fileURLWithPath:CommandLine.arguments[index+1])) }
    exit(succeeded ? 0 : 1)
}
if let index = CommandLine.arguments.firstIndex(of:"--native-account-settings-render") {
    guard CommandLine.arguments.indices.contains(index+1) else { exit(2) }
    let directory = URL(fileURLWithPath:CommandLine.arguments[index+1],isDirectory:true)
    let application = NSApplication.shared;application.setActivationPolicy(.prohibited)
    DispatchQueue.global().asyncAfter(deadline:.now()+25) { exit(2) }
    Task { @MainActor in exit(await NativeNotificationSettingsFixture.renderAccountSettings(to:directory) ? 0 : 1) };application.run();exit(1)
}
if [NativeNotificationSettingsFixture.regionalBundleID,NativeNotificationSettingsFixture.regionalAXBundleID].contains(Bundle.main.bundleIdentifier ?? "") {
    MainActor.assumeIsolated { NativeNotificationSettingsFixture.runRegionalChecks() };exit(0)
}
if Bundle.main.bundleIdentifier == NativeConversationDropFixture.bundleID {
    MainActor.assumeIsolated { NativeConversationDropFixture.run() };exit(0)
}
if Bundle.main.bundleIdentifier == NativeWebhookRecoveryChecks.bundleID {
    MainActor.assumeIsolated { NativeWebhookRecoveryChecks.run() };exit(0)
}
if let index = CommandLine.arguments.firstIndex(of:"--native-notification-settings-render") {
    guard CommandLine.arguments.indices.contains(index+1) else { exit(2) }
    let directory = URL(fileURLWithPath:CommandLine.arguments[index+1],isDirectory:true)
    let application = NSApplication.shared;application.setActivationPolicy(.prohibited)
    DispatchQueue.global().asyncAfter(deadline:.now()+25) { exit(2) }
    Task { @MainActor in exit(await NativeNotificationSettingsFixture.render(to:directory) ? 0 : 1) };application.run();exit(1)
}
if let index = CommandLine.arguments.firstIndex(of:"--native-attachment-review-render") {
    guard CommandLine.arguments.indices.contains(index+1) else { exit(2) }
    let directory = URL(fileURLWithPath:CommandLine.arguments[index+1],isDirectory:true)
    let application = NSApplication.shared;application.setActivationPolicy(.prohibited)
    DispatchQueue.global().asyncAfter(deadline:.now()+25) { exit(2) }
    Task { @MainActor in exit(await NativeAttachmentReviewFixture.render(to:directory) ? 0 : 1) };application.run();exit(1)
}
if Bundle.main.bundleIdentifier == NativeTimelineChecks.bundleID || Bundle.main.bundleIdentifier == NativeTimelineChecks.mixedHistoryBundleID {
    MainActor.assumeIsolated { NativeTimelineChecks.run() };exit(0)
}
if Bundle.main.bundleIdentifier == NativeYouTubeChecks.bundleID {
    MainActor.assumeIsolated { NativeYouTubeChecks.run() };exit(0)
}
if let index = CommandLine.arguments.firstIndex(of:"--native-encrypted-conversation-process") {
    guard CommandLine.arguments.indices.contains(index+2) else { exit(2) }
    let directory = URL(fileURLWithPath:CommandLine.arguments[index+1],isDirectory:true),phase = CommandLine.arguments[index+2]
    Task { @MainActor in exit(await NativeEncryptedConversationProcessFixture.run(directory:directory,phase:phase) ? 0 : 1) };dispatchMain()
}
if Bundle.main.bundleIdentifier == NativeEncryptedConversationChecks.bundleID {
    MainActor.assumeIsolated { NativeEncryptedConversationChecks.run() };exit(0)
}
if let index = CommandLine.arguments.firstIndex(of:"--native-encrypted-conversation-render") {
    guard CommandLine.arguments.indices.contains(index+1) else { exit(2) }
    let output = URL(fileURLWithPath:CommandLine.arguments[index+1],isDirectory:true),application = NSApplication.shared
    application.setActivationPolicy(.prohibited);DispatchQueue.global().asyncAfter(deadline:.now()+40) { exit(2) }
    Task { @MainActor in exit(await NativeEncryptedConversationUIFixture.render(to:output) ? 0 : 1) };application.run();exit(1)
}
if let index = CommandLine.arguments.firstIndex(of:"--native-preview-checks-panel-render") {
    guard CommandLine.arguments.indices.contains(index+1) else { exit(2) }
    let output = URL(fileURLWithPath:CommandLine.arguments[index+1]);let application = NSApplication.shared;application.setActivationPolicy(.prohibited)
    DispatchQueue.global().asyncAfter(deadline:.now()+20) { exit(2) }
    Task { @MainActor in exit(await NativeSearchPreviewChecks.renderPanel(to:output) ? 0 : 1) };application.run();exit(1)
}
if [NativeSearchPreviewChecks.bundleID,NativeSearchPreviewChecks.sidebarBundleID].contains(Bundle.main.bundleIdentifier ?? "") {
    MainActor.assumeIsolated { NativeSearchPreviewChecks.run() };exit(0)
}
if let index = CommandLine.arguments.firstIndex(of:"--native-search-results-render") {
    guard CommandLine.arguments.indices.contains(index+1) else { exit(2) }
    let directory = URL(fileURLWithPath:CommandLine.arguments[index+1],isDirectory:true)
    let application = NSApplication.shared;application.setActivationPolicy(.prohibited)
    DispatchQueue.global().asyncAfter(deadline:.now()+20) { exit(2) }
    Task { @MainActor in exit(await NativeSearchResultsUIFixture.render(to:directory) ? 0 : 1) };application.run();exit(1)
}
if let index = CommandLine.arguments.firstIndex(of:"--native-poll-attachment-render") {
    guard CommandLine.arguments.indices.contains(index+1) else { exit(2) }
    let directory = URL(fileURLWithPath:CommandLine.arguments[index+1],isDirectory:true)
    let application = NSApplication.shared;application.setActivationPolicy(.prohibited)
    DispatchQueue.global().asyncAfter(deadline:.now()+20) { exit(2) }
    Task { @MainActor in exit(await NativePollAttachmentUIFixture.render(to:directory) ? 0 : 1) };application.run();exit(1)
}
if let index = CommandLine.arguments.firstIndex(of:"--native-snippet-import-render") {
    guard CommandLine.arguments.indices.contains(index+1) else { exit(2) }
    let directory = URL(fileURLWithPath:CommandLine.arguments[index+1],isDirectory:true)
    let application = NSApplication.shared;application.setActivationPolicy(.prohibited)
    DispatchQueue.global().asyncAfter(deadline:.now()+20) { exit(2) }
    Task { @MainActor in exit(await NativeSnippetImportUIFixture.render(to:directory) ? 0 : 1) };application.run();exit(1)
}
if let index = CommandLine.arguments.firstIndex(of:"--native-snippet-revision-render") {
    guard CommandLine.arguments.indices.contains(index+1) else { exit(2) }
    let directory = URL(fileURLWithPath:CommandLine.arguments[index+1],isDirectory:true)
    let application = NSApplication.shared;application.setActivationPolicy(.prohibited)
    DispatchQueue.global().asyncAfter(deadline:.now()+20) { exit(2) }
    Task { @MainActor in exit(await NativeSnippetRevisionUIFixture.render(to:directory) ? 0 : 1) };application.run();exit(1)
}
if let index = CommandLine.arguments.firstIndex(of:"--native-search-suggestions-render") {
    guard CommandLine.arguments.indices.contains(index+1) else { exit(2) }
    let directory = URL(fileURLWithPath:CommandLine.arguments[index+1],isDirectory:true)
    let application = NSApplication.shared;application.setActivationPolicy(.prohibited)
    DispatchQueue.global().asyncAfter(deadline:.now()+20) { exit(2) }
    Task { @MainActor in exit(await NativeSearchSuggestionUIFixture.render(to:directory) ? 0 : 1) };application.run();exit(1)
}
if let index = CommandLine.arguments.firstIndex(of:"--native-encrypted-join-contract") {
    guard CommandLine.arguments.indices.contains(index+2) else { exit(2) }
    let directory = URL(fileURLWithPath:CommandLine.arguments[index+1],isDirectory:true),phase = CommandLine.arguments[index+2]
    DispatchQueue.global().asyncAfter(deadline:.now()+20) { exit(2) }
    Task { @MainActor in exit(await NativeEncryptedJoinProcessFixture.run(directory:directory,phase:phase) ? 0 : 1) };dispatchMain()
}
if let index = CommandLine.arguments.firstIndex(of:"--native-encrypted-creation-render") {
    guard CommandLine.arguments.indices.contains(index+1) else { exit(2) }
    let directory = URL(fileURLWithPath:CommandLine.arguments[index+1],isDirectory:true)
    let application = NSApplication.shared;application.setActivationPolicy(.prohibited)
    DispatchQueue.global().asyncAfter(deadline:.now()+20) { exit(2) }
    Task { @MainActor in exit(await NativeEncryptedCreationUIFixture.render(to:directory) ? 0 : 1) };application.run();exit(1)
}
if let index = CommandLine.arguments.firstIndex(of:"--native-channel-invitation-render") {
    guard CommandLine.arguments.indices.contains(index+1) else { exit(2) }
    let directory = URL(fileURLWithPath:CommandLine.arguments[index+1],isDirectory:true)
    let application = NSApplication.shared;application.setActivationPolicy(.prohibited)
    DispatchQueue.global().asyncAfter(deadline:.now()+20) { exit(2) }
    Task { @MainActor in exit(await NativeChannelInvitationUIFixture.render(to:directory) ? 0 : 1) };application.run();exit(1)
}
if let index = CommandLine.arguments.firstIndex(of:"--native-forward-recovery-contract") {
    guard CommandLine.arguments.indices.contains(index+2) else { exit(2) }
    let directory = URL(fileURLWithPath:CommandLine.arguments[index+1],isDirectory:true),phase = CommandLine.arguments[index+2]
    Task { @MainActor in exit(await NativeForwardRecoveryFixture.runContract(directory:directory,phase:phase) ? 0 : 1) };dispatchMain()
}
if let index = CommandLine.arguments.firstIndex(of:"--native-forward-recovery-render") {
    guard CommandLine.arguments.indices.contains(index+1) else { exit(2) }
    let directory = URL(fileURLWithPath:CommandLine.arguments[index+1],isDirectory:true)
    let application = NSApplication.shared;application.setActivationPolicy(.prohibited)
    DispatchQueue.global().asyncAfter(deadline:.now()+20) { exit(2) }
    Task { @MainActor in exit(await NativeForwardRecoveryFixture.render(to:directory) ? 0 : 1) };application.run();exit(1)
}
if let index = CommandLine.arguments.firstIndex(of:"--native-conversion-recovery-contract") {
    guard CommandLine.arguments.indices.contains(index+2) else { exit(2) }
    let directory = URL(fileURLWithPath:CommandLine.arguments[index+1],isDirectory:true),phase = CommandLine.arguments[index+2]
    Task { @MainActor in exit(await NativeConversionRecoveryFixture.runContract(directory:directory,phase:phase) ? 0 : 1) };dispatchMain()
}
if let index = CommandLine.arguments.firstIndex(of:"--native-conversion-recovery-render") {
    guard CommandLine.arguments.indices.contains(index+1) else { exit(2) }
    let directory = URL(fileURLWithPath:CommandLine.arguments[index+1],isDirectory:true)
    let application = NSApplication.shared;application.setActivationPolicy(.prohibited)
    DispatchQueue.global().asyncAfter(deadline:.now()+20) { exit(2) }
    Task { @MainActor in exit(await NativeConversionRecoveryFixture.render(to:directory) ? 0 : 1) };application.run();exit(1)
}
if Bundle.main.bundleIdentifier == "com.costwisegroup.synology-chat-native.conversion-recovery-fixture" {
    MainActor.assumeIsolated { NativeConversionRecoveryFixture.run() };exit(0)
}

if let index = CommandLine.arguments.firstIndex(of:"--native-slash-recovery-contract") {
    guard CommandLine.arguments.indices.contains(index+2) else { exit(2) }
    let directory = URL(fileURLWithPath:CommandLine.arguments[index+1],isDirectory:true),phase = CommandLine.arguments[index+2]
    Task { @MainActor in exit(await NativeSlashRecoveryFixture.runContract(directory:directory,phase:phase) ? 0 : 1) }
    dispatchMain()
}
if let index = CommandLine.arguments.firstIndex(of:"--native-slash-recovery-render") {
    guard CommandLine.arguments.indices.contains(index+1) else { exit(2) }
    let directory = URL(fileURLWithPath:CommandLine.arguments[index+1],isDirectory:true)
    let application = NSApplication.shared;application.setActivationPolicy(.prohibited)
    DispatchQueue.global().asyncAfter(deadline:.now()+20) { exit(2) }
    Task { @MainActor in exit(await NativeSlashRecoveryFixture.render(to:directory) ? 0 : 1) }
    application.run();exit(1)
}
if Bundle.main.bundleIdentifier == "com.costwisegroup.synology-chat-native.slash-recovery-fixture" {
    MainActor.assumeIsolated { NativeSlashRecoveryFixture.run() }
    exit(0)
}

if Bundle.main.bundleIdentifier == "com.costwisegroup.synology-chat-native.channel-settings-fixture" {
    MainActor.assumeIsolated { NativeChannelSettingsUIFixture.run() }
    exit(0)
}
if Bundle.main.bundleIdentifier == "com.costwisegroup.synology-chat-native.bot-recovery-fixture" {
    MainActor.assumeIsolated { NativeBotAttachmentsFixture.runRecoveryFixture() }
    exit(0)
}
if Bundle.main.bundleIdentifier == "com.costwisegroup.synology-chat-native.encrypted-archive-fixture" {
    MainActor.assumeIsolated { NativeEncryptedArchiveUIFixture.run() }
    exit(0)
}
if let index = CommandLine.arguments.firstIndex(where: { ["--native-inline-audio-render", "--native-file-open-render"].contains($0) }), CommandLine.arguments.indices.contains(index + 1) {
    let directory = URL(fileURLWithPath: CommandLine.arguments[index + 1], isDirectory: true)
    let fixtureApp = NSApplication.shared
    fixtureApp.setActivationPolicy(.prohibited)
    DispatchQueue.global().asyncAfter(deadline: .now() + 20) {
        fputs("Offscreen fixture timed out without opening a window.\n", stderr)
        exit(2)
    }
    Task { @MainActor in
        let result: Bool
        if CommandLine.arguments[index] == "--native-file-open-render" { result = NativeSavedFileOpenRenderFixture.render(to: directory) }
        else { result = await NativeInlineAudioRenderFixture.render(to: directory) }
        exit(result ? 0 : 1)
    }
    fixtureApp.run()
    exit(1)
}

#endif

if NativeChatAppConfiguration.standalone {
    ChatLog.start(folder: ChatLog.folder(product: NativeChatAppConfiguration.productName),
                  version: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown")
}
let app = NSApplication.shared
// Synchronous process entry is on the main thread. Capture before menus and
// account models, without an asynchronous startup gap.
let interfaceLanguagePreferences = MainActor.assumeIsolated {
    let preferences = NativeInterfaceLanguagePreferences.forLaunch(native:NativeChatAppConfiguration.standalone,defaults:.standard)
    if let preferences { NativeInterfaceLanguageRuntime.shared.capture(preferences.activeLanguage) }
    return preferences
}
let delegate = AppDelegate(interfaceLanguagePreferences:interfaceLanguagePreferences)
app.delegate = delegate
app.setActivationPolicy(.regular)
MenuBuilder.install()
app.run()
