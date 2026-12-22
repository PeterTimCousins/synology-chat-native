#if DEBUG
import AppKit
import AVFoundation
import XCTest
@testable import SynologyChatNative

@MainActor final class NativeMediaPlaybackIntentTests:XCTestCase {
    func testRecordingTimesUseTwoDigitMinutesAndIncludeElapsedHours() {
        for (seconds, expected) in [(0.0, "00:00"), (3.9, "00:03"), (65, "01:05"),
                                    (3599.999, "59:59"), (3600, "1:00:00"),
                                    (3661, "1:01:01"), (864001, "240:00:01")] {
            XCTAssertEqual(NativeMediaPlayback.timeLabel(seconds), expected)
        }
        for seconds in [-1.0, .nan, .infinity, .greatestFiniteMagnitude] {
            XCTAssertEqual(NativeMediaPlayback.timeLabel(seconds), "00:00")
        }
    }

    private func make(_ completions:NSMutableArray, wave: Data = NativeSyntheticMedia.wave()) async throws -> NativeMediaPlayback {
        let silent = Data(wave.prefix(44))+Data(repeating:0,count:wave.count-44)
        let playback = try await NativeMediaPlayback.load(silent,kind:.audio,filename:"Synthetic silent intent.wav",replaySeek:{ completion in completions.add(Completion(completion)) })
        playback.setVolume(0)
        return playback
    }
    private final class Completion:NSObject {
        let run:(Bool)->Void
        init(_ run:@escaping (Bool)->Void) { self.run = run }
    }
    private func drain() async {
        for _ in 0..<6 { await Task.yield() }
    }
    func testPlayingTheLastThirtyMillisecondsFinishesBeforeOfferingReplay() async throws {
        let completions = NSMutableArray()
        let playback = try await make(completions)
        defer { playback.dispose() }
        let ended = expectation(forNotification: .AVPlayerItemDidPlayToEndTime, object: playback.player.currentItem)
        playback.seek(to: playback.duration - 0.030)
        playback.togglePlayback()
        XCTAssertEqual(completions.count, 0, "The final part of a recording must still be playable")
        await fulfillment(of: [ended], timeout: 2)
        playback.togglePlayback()
        XCTAssertEqual(completions.count, 1, "Play after the natural end should rewind")
    }
    func testSeekingToTheExactLastSampleOffersReplayForFractionalDurations() async throws {
        var wave = NativeSyntheticMedia.wave()
        wave.append(Data(repeating: 0, count: 22)) // Eleven additional 22,050 Hz samples.
        for (offset, length) in [(4, wave.count - 8), (40, wave.count - 44)] {
            var value = UInt32(length).littleEndian
            withUnsafeBytes(of: &value) { wave.replaceSubrange(offset..<offset + 4, with: $0) }
        }
        let completions = NSMutableArray()
        let playback = try await make(completions, wave: wave)
        defer { playback.dispose() }
        let item = try XCTUnwrap(playback.player.currentItem)
        for _ in 0..<100 where item.status != .readyToPlay { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(item.status, .readyToPlay)
        playback.seek(to: playback.duration)
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(playback.player.currentTime().seconds, playback.duration, accuracy: 0.00001)
        playback.togglePlayback()
        XCTAssertEqual(completions.count, 1)
    }
    func testSecondToggleCancelsPendingReplayInsteadOfStartingAnotherSeek() async throws {
        let completions = NSMutableArray(),playback = try await make(completions)
        defer { playback.dispose() }
        playback.seek(to:playback.duration);playback.togglePlayback()
        XCTAssertEqual(completions.count,1)
        XCTAssertTrue(playback.isPlaying,"Pending replay must offer Pause immediately")
        playback.togglePlayback()
        XCTAssertEqual(completions.count,1,"A pause request must not initiate another replay")
        XCTAssertFalse(playback.isPlaying)
        (completions[0] as! Completion).run(true);await drain()
        XCTAssertEqual(playback.player.rate,0);XCTAssertFalse(playback.isPlaying)
    }
    func testPausedScrubDoesNotReviveCancelledReplay() async throws {
        let completions = NSMutableArray(),playback = try await make(completions)
        defer { playback.dispose() }
        playback.seek(to:playback.duration);playback.togglePlayback()
        playback.togglePlayback() // Explicit pause before scrubbing.
        playback.seek(to:playback.duration/2)
        (completions[0] as! Completion).run(true);await drain()
        XCTAssertEqual(playback.player.rate,0,"Superseded replay must not turn a paused scrub into playback")
        XCTAssertFalse(playback.isPlaying)
    }
    func testScrubbingWhileReplayPendingPreservesPlayIntentAndNextPauseWins() async throws {
        let completions = NSMutableArray(),playback = try await make(completions)
        defer { playback.dispose() }
        playback.seek(to:playback.duration);playback.togglePlayback()
        playback.seek(to:playback.duration/2)
        XCTAssertTrue(playback.isPlaying);XCTAssertGreaterThan(playback.player.rate,0)
        playback.togglePlayback();XCTAssertFalse(playback.isPlaying)
        (completions[0] as! Completion).run(true);await drain()
        XCTAssertEqual(playback.player.rate,0);XCTAssertFalse(playback.isPlaying)
    }
    func testOldCompletionCannotRetireANewerPendingReplayAndDisposeRejectsBoth() async throws {
        let completions = NSMutableArray(),playback = try await make(completions)
        playback.seek(to:playback.duration);playback.togglePlayback();playback.togglePlayback()
        playback.seek(to:playback.duration);playback.togglePlayback()
        XCTAssertEqual(completions.count,2)
        (completions[0] as! Completion).run(true);await drain()
        XCTAssertEqual(playback.player.rate,0);XCTAssertTrue(playback.isPlaying)
        playback.dispose();(completions.lastObject as! Completion).run(true);await drain()
        XCTAssertNil(playback.player.currentItem);XCTAssertEqual(playback.player.rate,0);XCTAssertFalse(playback.isPlaying)
    }
    func testFailedReplayCanRetryAndSuccessfulCompletionUsesLatestRate() async throws {
        let completions = NSMutableArray(),playback = try await make(completions)
        defer { playback.dispose() }
        playback.seek(to:playback.duration);playback.togglePlayback()
        (completions[0] as! Completion).run(false);await drain()
        XCTAssertFalse(playback.isPlaying);XCTAssertEqual(playback.player.rate,0)
        playback.seek(to:playback.duration) // Retry from an explicit end position, independent of periodic observer timing.
        playback.togglePlayback();XCTAssertEqual(completions.count,2)
        playback.setRate(2)
        (completions[1] as! Completion).run(true);await drain()
        XCTAssertEqual(playback.player.rate,2);XCTAssertTrue(playback.isPlaying)
    }
    func testPlaybackFailureRetiresPendingReplayBeforeLateCompletion() async throws {
        let completions = NSMutableArray(),playback = try await make(completions)
        defer { playback.dispose() }
        playback.seek(to:playback.duration);playback.togglePlayback()
        NotificationCenter.default.post(name:.AVPlayerItemFailedToPlayToEndTime,object:playback.player.currentItem)
        await drain();XCTAssertNotNil(playback.failure);XCTAssertFalse(playback.isPlaying)
        (completions[0] as! Completion).run(true);await drain()
        XCTAssertEqual(playback.player.rate,0);XCTAssertFalse(playback.isPlaying)
    }

}
#endif
