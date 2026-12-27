import AppKit
import AVFoundation
import AVKit
import SwiftUI

struct NativeAudioVolume: Equatable {
    private(set) var level: Float = 1
    private var lastAudible: Float = 1

    mutating func set(_ level: Float) {
        guard level.isFinite else { return }
        self.level = min(1, max(0, level))
        if self.level > 0 { lastAudible = self.level }
    }

    mutating func toggleMute() { set(level == 0 ? lastAudible : 0) }
}

/// The player sees a private local file or an opaque resource URL, never a NAS session URL.
@MainActor final class NativeMediaPlayback:ObservableObject {
    let player:AVPlayer
    let kind:NativeDocumentKind
    let file:URL?
    private let endTime: CMTime
    var duration: Double { endTime.seconds }
    @Published private(set) var failure:String?
    @Published private(set) var time:Double = 0
    @Published private(set) var isPlaying = false { didSet { if isPlaying, !oldValue { onPlay?() } } }
    /// Whoever holds several recordings pauses the others. The video controls start playback by themselves.
    var onPlay: (() -> Void)?
    @Published private(set) var audioVolume = NativeAudioVolume()
    var volume: Float { audioVolume.level }
    @Published private(set) var rate:Float = 1
    private var timeObserver:Any?
    private var playingObservation:NSKeyValueObservation?
    private var statusObservation:NSKeyValueObservation?
    private var failureObserver:NSObjectProtocol?
    private var endObserver:NSObjectProtocol?
    /// The length of some files is only an estimate, so the sound can end before it.
    private var ended = false
    struct RetryState {
        var shouldPlay = false
        var position: Double = 0
        var volume = NativeAudioVolume()
        var muted = false
        var speed: Float = 1
    }

    private weak var sequentialMedia: ChatSequentialMediaRead?
    private var audioPaused = false { didSet { updateSequentialPlayback() } }
    /// Sound is only started and paused here, so its own pause counts before what AVPlayer still reports. A video has the system's controls.
    private var running: Bool { player.rate > 0 && !(kind == .audio && audioPaused) }
    private var pendingSeek: (id: UUID, position: Double)? { didSet { updateSequentialPlayback() } }

    private func updateSequentialPlayback() {
        if kind == .audio { sequentialMedia?.setPaused(audioPaused && pendingSeek == nil && replayRequest == nil) }
    }
    private var playingBeforeFailure: Bool?
    private var positionBeforeFailure: Double?
    var retryState: RetryState {
        let current = positionBeforeFailure ?? pendingSeek?.position ?? player.currentTime().seconds
        var currentVolume = audioVolume
        currentVolume.set(player.volume)
        return RetryState(shouldPlay: playingBeforeFailure ?? (isPlaying || player.rate > 0),
                          position: replayRequest != nil ? 0 : ended ? duration : (current.isFinite ? current : time), volume: currentVolume,
                          muted: player.isMuted, speed: player.defaultRate)
    }

    func restore(_ state: RetryState) {
        audioPaused = !state.shouldPlay
        player.isMuted = state.muted
        applyVolume(state.volume)
        if state.speed.isFinite, state.speed > 0 {
            rate = state.speed
            player.defaultRate = state.speed
        }
        if state.position > 0 && !(state.shouldPlay && state.position >= duration) { seek(to: state.position) }
        // Retry continues from the saved time, including the last frames of a clip.
        if state.shouldPlay {
            player.playImmediately(atRate: rate)
            isPlaying = true
        }
    }

    private var disposed = false
    private var replayRequest:UUID? { didSet { updateSequentialPlayback() } }
    private var resourceLoader: NativeMediaResourceLoader?
    private let replaySeek: ((@escaping (Bool)->Void)->Void)?
    private init(file:URL?,kind:NativeDocumentKind,asset:AVURLAsset,duration:CMTime,resourceLoader: NativeMediaResourceLoader? = nil,replaySeek: ((@escaping (Bool)->Void)->Void)? = nil) {
        self.file = file;self.kind = kind;self.endTime = duration
        self.resourceLoader = resourceLoader
        self.replaySeek = replaySeek
        let item = AVPlayerItem(asset:asset)
        player = AVPlayer(playerItem:item)
        player.actionAtItemEnd = .pause;player.allowsExternalPlayback = false
        timeObserver = player.addPeriodicTimeObserver(forInterval:CMTime(seconds:0.1,preferredTimescale:600),queue:.main) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, !self.disposed, self.pendingSeek == nil else { return }
                let seconds = self.player.currentTime().seconds
                if seconds.isFinite { self.time = min(self.duration, max(0, seconds)) }
            }
        }
        playingObservation = player.observe(\.timeControlStatus,options:[.new]) { [weak self] _,_ in
            Task { @MainActor [weak self] in
                guard let self,!self.disposed else { return }
                // AVPlayer can still report the start that a pause has just ended. Taken for a new start, it would stop the other recording.
                if self.player.rate > 0,!self.running { self.player.pause() }
                // Read current state rather than publishing an old queued KVO
                // snapshot over a newer play/pause or pending replay intent.
                self.isPlaying = self.replayRequest != nil || self.running
            }
        }
        statusObservation = item.observe(\.status,options:[.new]) { [weak self] item,_ in
            guard item.status == .failed else { return }
            Task { @MainActor [weak self] in self?.reportFailure() }
        }
        // A failed resource read can leave AVPlayer waiting indefinitely during a seek.
        resourceLoader?.onFailure = { [weak self] in self?.reportFailure() }
        failureObserver = NotificationCenter.default.addObserver(forName:.AVPlayerItemFailedToPlayToEndTime,object:item,queue:.main) { [weak self] _ in
            Task { @MainActor [weak self] in self?.reportFailure() }
        }
        endObserver = NotificationCenter.default.addObserver(forName:.AVPlayerItemDidPlayToEndTime,object:item,queue:.main) { [weak self] _ in
            Task { @MainActor [weak self] in
                // A video is started again by the system's controls, which would leave this set.
                guard let self,!self.disposed,self.kind == .audio,self.pendingSeek == nil,self.replayRequest == nil,self.player.rate == 0 else { return }
                self.ended = true
            }
        }
    }
    static func stream(kind: NativeDocumentKind, filename: String, byteCount: Int64, sequential: ChatSequentialMediaRead? = nil,
                       read: @escaping @MainActor (ChatMediaByteRange) async throws -> Data) async throws -> NativeMediaPlayback {
        guard kind.isMedia, byteCount > 0 else { throw ChatAPIError.invalidResponse }
        try Task.checkCancellation()
        let loader = try NativeMediaResourceLoader(filename: filename, byteCount: byteCount, read: read)
        let asset = AVURLAsset(url: loader.url, options: [AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue])
        loader.attach(to: asset)
        // AVFoundation otherwise retries metadata reads after a terminal transfer error.
        loader.onFailure = { [weak asset] in asset?.cancelLoading() }
        do {
            return try await withTaskCancellationHandler(operation: {
                let playable = try await asset.load(.isPlayable)
                let tracks = try await asset.loadTracks(withMediaType: kind == .video ? .video : .audio)
                let duration = try await asset.load(.duration)
                try Task.checkCancellation()
                guard playable, !tracks.isEmpty, duration.seconds.isFinite, duration.seconds > 0 else { throw ChatAPIError.invalidResponse }
                let playback = NativeMediaPlayback(file: nil, kind: kind, asset: asset, duration: duration, resourceLoader: loader)
                playback.sequentialMedia = sequential
                return playback
            }, onCancel: {
                Task { @MainActor in loader.dispose(); asset.cancelLoading() }
            })
        } catch {
            let transferError = loader.lastError
            loader.dispose(); asset.cancelLoading()
            if Task.isCancelled { throw CancellationError() }
            if let transferError { throw transferError }
            if error is CancellationError { throw CancellationError() }
            throw ChatTransferError(interfaceKey: "This media could not be played. Try again, or save the original to open it in another app.")
        }
    }
    static func load(_ data:Data,kind:NativeDocumentKind,filename:String,replaySeek: ((@escaping (Bool)->Void)->Void)? = nil) async throws -> NativeMediaPlayback {
        guard kind == .audio || kind == .video,data.count <= kind.limit else { throw ChatAPIError.invalidResponse }
        try Task.checkCancellation()
        let suffix = (filename as NSString).pathExtension.lowercased()
        let file = try NativeMediaTemporaryFiles.shared.create(extension:suffix)
        do {
            try data.write(to:file,options:.atomic)
            try FileManager.default.setAttributes([.posixPermissions:0o600],ofItemAtPath:file.path)
            let asset = AVURLAsset(url:file,options:[AVURLAssetReferenceRestrictionsKey:AVAssetReferenceRestrictions.forbidAll.rawValue])
            let playable = try await asset.load(.isPlayable)
            let tracks = try await asset.loadTracks(withMediaType:kind == .video ? .video : .audio)
            let duration = try await asset.load(.duration)
            try Task.checkCancellation()
            guard playable,!tracks.isEmpty,duration.seconds.isFinite,duration.seconds > 0 else { throw ChatTransferError(interfaceKey:"This media format cannot be played on this Mac. Save the original to open it in another app.") }
            return NativeMediaPlayback(file:file,kind:kind,asset:asset,duration:duration,replaySeek:replaySeek)
        } catch {
            NativeMediaTemporaryFiles.shared.remove(file)
            if Task.isCancelled { throw CancellationError() }
            throw ChatTransferError(interfaceKey:"This media could not be played. Try again, or save the original to open it in another app.")
        }
    }
    func pause() {
        guard !disposed,replayRequest != nil || isPlaying || player.rate > 0 else { return }
        audioPaused = true
        replayRequest = nil;player.pause();isPlaying = false
    }
    func togglePlayback() {
        guard !disposed,failure == nil else { return }
        if replayRequest != nil || running { pause();return }
        audioPaused = false
        if time >= duration || ended {
            ended = false
            pendingSeek = nil
            let request = UUID();replayRequest = request;isPlaying = true
            let completion:(Bool)->Void = { [weak self] done in
                Task { @MainActor [weak self] in
                    guard let self,!self.disposed,self.replayRequest == request else { return }
                    self.replayRequest = nil
                    guard done,self.failure == nil else { self.isPlaying = false;return }
                    self.player.playImmediately(atRate:self.rate);self.isPlaying = true
                }
            }
            if let replaySeek { replaySeek(completion) }
            else { player.seek(to:.zero,toleranceBefore:.zero,toleranceAfter:.zero,completionHandler:completion) }
        } else { player.playImmediately(atRate:rate);isPlaying = true }
    }
    func seek(to seconds:Double) {
        guard !disposed,seconds.isFinite else { return }
        let wasReplaying = replayRequest != nil
        replayRequest = nil;ended = false
        time = min(duration,max(0,seconds))
        let target = time == duration ? endTime : CMTime(seconds: time, preferredTimescale: 1_000_000_000)
        let request = UUID()
        pendingSeek = (request, time)
        player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.pendingSeek?.id == request else { return }
                self.pendingSeek = nil
            }
        }
        // Scrubbing preserves the user's playback intent, including a replay
        // still waiting for its initial seek, without reviving its callback.
        if wasReplaying { player.playImmediately(atRate:rate);isPlaying = true }
    }
    func applyVolume(_ volume: NativeAudioVolume) {
        guard !disposed else { return }
        audioVolume = volume
        player.volume = volume.level
    }
    func setVolume(_ value: Float) {
        guard value.isFinite else { return }
        var updated = audioVolume
        updated.set(value)
        applyVolume(updated)
    }
    func toggleMute() {
        var updated = audioVolume
        updated.toggleMute()
        applyVolume(updated)
    }
    func setRate(_ value:Float) { guard !disposed,[Float(0.5),1,1.5,2].contains(value) else { return };rate = value;player.defaultRate = value;if player.rate > 0 { player.rate = value } }
    static func timeLabel(_ value: Double) -> String {
        let seconds = max(0, Int64(exactly: value.rounded(.down)) ?? 0)
        let minutesAndSeconds = String(format: "%02lld:%02lld", seconds / 60 % 60, seconds % 60)
        return seconds >= 3600 ? "\(seconds / 3600):" + minutesAndSeconds : minutesAndSeconds
    }
    func reportFailure() {
        guard !disposed, failure == nil else { return }
        positionBeforeFailure = retryState.position
        playingBeforeFailure = isPlaying || player.rate > 0
        replayRequest = nil;player.pause();isPlaying = false
        failure = "Playback stopped. Try again, or save the original to open it."
    }
    func dispose() {
        guard !disposed else { return };disposed = true;replayRequest = nil
        player.pause();player.replaceCurrentItem(with:nil);isPlaying = false
        if let timeObserver { player.removeTimeObserver(timeObserver) };timeObserver = nil
        playingObservation?.invalidate();playingObservation = nil
        statusObservation?.invalidate();statusObservation = nil
        if let failureObserver { NotificationCenter.default.removeObserver(failureObserver) };failureObserver = nil
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) };endObserver = nil
        resourceLoader?.dispose(); resourceLoader = nil
        if let file { NativeMediaTemporaryFiles.shared.remove(file) }
    }
    deinit {
        if let timeObserver { player.removeTimeObserver(timeObserver) }
        playingObservation?.invalidate()
        statusObservation?.invalidate()
        if let failureObserver { NotificationCenter.default.removeObserver(failureObserver) }
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        player.pause();player.replaceCurrentItem(with:nil)
        if let resourceLoader { Task { @MainActor in resourceLoader.dispose() } }
        if let file { NativeMediaTemporaryFiles.shared.remove(file) }
    }
}

struct NativeMediaPlayerView:View {
    @ObservedObject var playback:NativeMediaPlayback
    let retry:()->Void
    var body:some View {
        VStack(spacing:18) {
            if let failure = playback.failure {
                Image(systemName:"exclamationmark.triangle").font(.largeTitle).foregroundColor(NativeChatColors.warning)
                Text(failure).multilineTextAlignment(.center).foregroundColor(NativeChatColors.muted).padding(.horizontal,30)
                Button("Try again",action:retry).buttonStyle(NativeSendButtonStyle())
            } else {
                if playback.kind == .audio { NativeAudioControls(playback:playback) }
                else { NativeAVPlayerView(player:playback.player).frame(maxWidth:.infinity,maxHeight:.infinity).accessibilityLabel("Video playback") }
            }
        }.padding(playback.kind == .audio ? 24 : 0)
    }
}
struct NativeAudioSlider: View {
    enum Parameter { case position, volume }
    @ObservedObject var playback: NativeMediaPlayback
    let parameter: Parameter
    var focusForPlayback = false

    var body: some View {
        switch parameter {
        case .position:
            Control(value: Binding(get: { playback.time }, set: playback.seek),
                    maximum: playback.duration, label: NativeLocalizedStrings.text("Audio position"),
                    valueDescription: NativeLocalizedStrings.objects("%@ of %@", NativeMediaPlayback.timeLabel(playback.time),
                                                                    NativeMediaPlayback.timeLabel(playback.duration)),
                    keyboardPlayback: focusForPlayback ? playback : nil)
        case .volume:
            Self.volume(Binding(get: { playback.volume }, set: playback.setVolume))
        }
    }

    static func volume(_ level: Binding<Float>) -> Control {
        Control(value: Binding(get: { Double(level.wrappedValue) }, set: { level.wrappedValue = Float($0) }),
                maximum: 1, label: NativeLocalizedStrings.text("Audio volume"),
                valueDescription: NativeLocalizedStrings.integer("%lld percent", Int64((level.wrappedValue * 100).rounded())))
    }

    final class Slider: NSSlider {
        weak var keyboardPlayback: NativeMediaPlayback?

        override var acceptsFirstResponder: Bool {
            (keyboardPlayback != nil && isEnabled) || super.acceptsFirstResponder
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard keyboardPlayback != nil, isEnabled, let window, window.attachedSheet == nil,
                  window.firstResponder == nil || window.firstResponder === window else { return }
            window.makeFirstResponder(self)
        }

        override func keyDown(with event: NSEvent) {
            guard isEnabled, let keyboardPlayback, event.charactersIgnoringModifiers == " ",
                  event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty else {
                super.keyDown(with: event)
                return
            }
            if !event.isARepeat { keyboardPlayback.togglePlayback() }
        }
    }

    struct Control: NSViewRepresentable {
        @Binding var value: Double
        let maximum: Double
        let label: String
        let valueDescription: String
        var keyboardPlayback: NativeMediaPlayback?

        func makeCoordinator() -> Coordinator { Coordinator($value) }
        func makeNSView(context: Context) -> Slider {
            let slider = Slider()
            slider.cell = Cell()
            slider.keyboardPlayback = keyboardPlayback
            slider.isEnabled = context.environment.isEnabled
            slider.isContinuous = true
            slider.target = context.coordinator
            slider.action = #selector(Coordinator.change(_:))
            slider.setContentHuggingPriority(.defaultLow, for: .horizontal)
            return slider
        }
        func updateNSView(_ slider: Slider, context: Context) {
            slider.keyboardPlayback = keyboardPlayback
            context.coordinator.value = $value
            slider.controlSize = context.environment.controlSize == .small ? .small : .regular
            slider.trackFillColor = NSColor(NativeChatColors.accent)
            slider.isEnabled = context.environment.isEnabled
            slider.maxValue = maximum
            slider.doubleValue = value
            slider.cell?.setAccessibilityLabel(label)
            slider.cell?.setAccessibilityValueDescription(valueDescription)
        }
        @MainActor final class Coordinator: NSObject {
            var value: Binding<Double>
            init(_ value: Binding<Double>) { self.value = value }
            @objc func change(_ slider: NSSlider) {
                if slider.isEnabled { value.wrappedValue = slider.doubleValue }
            }
        }
    }
    final class Cell: NSSliderCell {
        override func accessibilityPerformIncrement() -> Bool { adjust(forward: true) }
        override func accessibilityPerformDecrement() -> Bool { adjust(forward: false) }
        private func adjust(forward: Bool) -> Bool {
            guard isEnabled else { return false }
            let step = min(5, (maxValue - minValue) * 0.05)
            let next = min(maxValue, max(minValue, doubleValue + (forward ? step : -step)))
            guard next != doubleValue else { return false }
            setAccessibilityValue(NSNumber(value: next))
            return true
        }
    }
}

private struct NativeAudioControls:View {
    @ObservedObject var playback:NativeMediaPlayback
    var body:some View {
        let speed = String(format: "%gx", playback.rate)
        VStack(spacing:28) {
            GeometryReader { space in
                let side = min(140, space.size.width, space.size.height)
                Image(systemName: "waveform").font(.system(size: max(1, side / 2), weight: .light))
                    .foregroundColor(NativeChatColors.muted)
                    .frame(width: side, height: side).background(NativeChatColors.surface)
                    .clipShape(RoundedRectangle(cornerRadius: side / 5)).frame(maxWidth: .infinity)
            }.frame(minHeight: 0, idealHeight: 140, maxHeight: 140).layoutPriority(-1).accessibilityHidden(true)
            VStack(spacing:20) {
                HStack(spacing:20) {
                    Button { playback.seek(to:playback.time-15) } label: { Image(systemName:"gobackward.15").font(.title2) }.accessibilityLabel("Back 15 seconds")
                    Button { playback.togglePlayback() } label: {
                        Image(systemName:playback.isPlaying ? "pause.fill" : "play.fill").font(.system(size:25,weight:.semibold))
                            .frame(width:60,height:60).foregroundColor(NativeChatColors.canvas).background(NativeChatColors.accent).clipShape(Circle())
                    }.accessibilityLabel(playback.isPlaying ? "Pause audio" : "Play audio")
                    Button { playback.seek(to:playback.time+15) } label: { Image(systemName:"goforward.15").font(.title2) }.accessibilityLabel("Forward 15 seconds")
                }.buttonStyle(.plain)
                VStack(spacing:8) {
                    NativeAudioSlider(playback: playback, parameter: .position, focusForPlayback: true)
                    HStack { Text(NativeMediaPlayback.timeLabel(playback.time));Spacer();Text(NativeMediaPlayback.timeLabel(playback.duration)) }.font(.system(size:12,design:.monospaced)).foregroundColor(NativeChatColors.muted)
                }
                HStack(spacing:12) {
                    Image(systemName:playback.volume == 0 ? "speaker.slash" : "speaker.wave.2").foregroundColor(NativeChatColors.muted)
                    NativeAudioSlider(playback: playback, parameter: .volume).frame(width: 120)
                    Spacer()
                    Menu { ForEach([Float(0.5),1,1.5,2],id:\.self) { value in Button(String(format:"%gx",value)) { playback.setRate(value) } } } label: { Text(speed).font(.callout.monospacedDigit())
                            .accessibilityLabel(Text("Playback speed") + Text(verbatim: ", " + speed)) }.menuStyle(.borderlessButton).tint(NativeChatColors.text).frame(width:60)
                }
            }.padding(24).background(NativeChatColors.surface).clipShape(RoundedRectangle(cornerRadius:18))
        }.frame(maxWidth:480).frame(maxWidth:.infinity,maxHeight:.infinity).padding(20)
    }
}
private final class NativeAttachmentVideoView: AVPlayerView {
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard player != nil, let window, window.attachedSheet == nil,
              window.firstResponder == nil || window.firstResponder === window else { return }
        window.makeFirstResponder(self)
    }
}

private struct NativeAVPlayerView:NSViewRepresentable {
    let player:AVPlayer
    func makeNSView(context:Context)->AVPlayerView {
        let view = NativeAttachmentVideoView();view.controlsStyle = .inline;view.showsSharingServiceButton = false
        view.allowsPictureInPicturePlayback = false;view.showsFullScreenToggleButton = true;view.player = player
        return view
    }
    func updateNSView(_ view:AVPlayerView,context:Context) { if view.player !== player { view.player = player } }
    static func dismantleNSView(_ view:AVPlayerView,coordinator:()) { view.player?.pause();view.player = nil }
}
