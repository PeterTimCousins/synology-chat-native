import SwiftUI

/// Playback lifetime and attachment identity belong to the parent card. These
/// controls do not start playback or acquire media when they appear.
struct NativeInlineAudioControls: View {
    @ObservedObject var playback: NativeMediaPlayback
    let retry: () -> Void
    let expand: () -> Void
    let stop: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let failure = playback.failure {
                HStack(alignment: .top, spacing: 7) {
                    Image(systemName: "exclamationmark.circle").foregroundColor(NativeChatColors.warning).accessibilityHidden(true)
                    Text(failure).font(.system(size: 12)).foregroundColor(NativeChatColors.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
                HStack(spacing: 6) {
                    Button("Retry", action: retry).buttonStyle(NativeSendButtonStyle())
                        .tint(NativeChatColors.accent).controlSize(.small)
                        .help("Try loading this audio again")
                    Spacer(minLength: 8)
                    expandButton
                    stopButton
                }
            } else {
                HStack(spacing: 10) {
                    Button(action: playback.togglePlayback) {
                        Image(systemName: playback.isPlaying ? "pause.fill" : "play.fill")
                            .font(.system(size: 12, weight: .semibold))
                            .offset(x: playback.isPlaying ? 0 : 1)
                            .foregroundColor(NativeChatColors.canvas)
                            .frame(width: 32, height: 32)
                            .background(NativeChatColors.accent, in: Circle())
                            .contentShape(Circle())
                    }.buttonStyle(.plain)
                        .accessibilityLabel(playback.isPlaying ? "Pause audio" : "Play audio")
                        .help(playback.isPlaying ? "Pause" : "Play")
                    NativeAudioSlider(playback: playback, parameter: .position).controlSize(.small)
                }
                HStack(spacing: 5) {
                    Text("\(NativeMediaPlayback.timeLabel(playback.time)) / \(NativeMediaPlayback.timeLabel(playback.duration))")
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .foregroundColor(NativeChatColors.muted).fixedSize()
                        .accessibilityLabel("Elapsed \(NativeMediaPlayback.timeLabel(playback.time)), duration \(NativeMediaPlayback.timeLabel(playback.duration))")
                    Spacer(minLength: 0)
                    speedMenu
                    volumeButton
                    expandButton
                    stopButton
                }
            }
        }.frame(minWidth: 240, maxWidth: 420, alignment: .leading)
    }
    private var speedMenu: some View {
        let speed = speedLabel(playback.rate)
        return Menu {
            ForEach([Float(0.5), 1, 1.5, 2], id: \.self) { rate in
                Button { playback.setRate(rate) } label: {
                    if playback.rate == rate { Label(speedLabel(rate), systemImage: "checkmark") }
                    else { Text(speedLabel(rate)) }
                }
            }
        } label: {
            Text(speed).accessibilityLabel(Text("Playback speed") + Text(verbatim: ", " + speed)).font(.system(size: 11, weight: .medium).monospacedDigit())
                .foregroundColor(NativeChatColors.muted).frame(width: 34, height: 30)
        }.menuStyle(.borderlessButton).tint(NativeChatColors.muted).menuIndicator(.hidden).fixedSize()
            .help("Playback speed")
    }
    private var volumeButton: some View {
        NativeInlineAudioVolume(volume: Binding(get: { playback.audioVolume }, set: playback.applyVolume))
    }
    private var expandButton: some View {
        Button(action: expand) { Image(systemName: "arrow.up.left.and.arrow.down.right") }
            .buttonStyle(NativeToolbarButtonStyle()).accessibilityLabel("Expand audio player")
            .help("Open full audio player")
    }
    private var stopButton: some View {
        Button(action: stop) { Image(systemName: "xmark") }
            .buttonStyle(NativeToolbarButtonStyle()).accessibilityLabel("Stop and close audio")
            .help("Stop and close audio")
    }
    private func speedLabel(_ rate: Float) -> String { String(format: "%g×", rate) }
}

/// The volume popover also works before a recording has been requested.
struct NativeInlineAudioVolume: View {
    @Binding var volume: NativeAudioVolume
    @State private var showingVolume = false

    var body: some View {
        Button { showingVolume.toggle() } label: {
            Image(systemName: volume.level == 0 ? "speaker.slash" : "speaker.wave.2")
        }.buttonStyle(NativeToolbarButtonStyle())
            .accessibilityLabel("Audio volume").accessibilityValue("\(Int((volume.level * 100).rounded())) percent")
            .help("Volume and mute")
            .popover(isPresented: $showingVolume, arrowEdge: .bottom) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Volume").font(.system(size: 12, weight: .semibold)).foregroundColor(NativeChatColors.text)
                    HStack(spacing: 8) {
                        Button { volume.toggleMute() } label: {
                            Image(systemName: volume.level == 0 ? "speaker.slash.fill" : "speaker.wave.2.fill")
                        }.buttonStyle(NativeToolbarButtonStyle())
                            .accessibilityLabel(volume.level == 0 ? "Unmute audio" : "Mute audio")
                            .help(volume.level == 0 ? "Unmute" : "Mute")
                        NativeAudioSlider.volume(Binding(get: { volume.level }, set: { volume.set($0) }))
                            .controlSize(.small)
                    }
                }.padding(12).frame(width: 190)
            }
    }
}
