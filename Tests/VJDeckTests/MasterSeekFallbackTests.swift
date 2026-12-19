import AppKit
import QuartzCore
import XCTest

final class MasterSeekFallbackTests: XCTestCase {
    func testEarlyScrubSampleNeverLeadsToBackwardPlaybackStep() {
        for path in [MediaFrameMetadata.Path.preview, .cache, .recent, .fallback, .scrub, .seek] {
            var hit = MediaFrameMetadata(pts: 30.1, loadID: 1, generation: .init(seek: 5, loop: 0), path: path)
            XCTAssertTrue(PlayerViewModel.MediaFrameSnapshot.isAheadOfPlayback(hit, time: 30))
            XCTAssertFalse(PlayerViewModel.MediaFrameSnapshot.isAheadOfPlayback(hit, time: 30.099))
            XCTAssertFalse(PlayerViewModel.MediaFrameSnapshot.isAheadOfPlayback(hit, time: -1))
            hit.playingSeekTime = 30
            XCTAssertTrue(PlayerViewModel.MediaFrameSnapshot.isAheadOfPlayback(hit, time: -1))
            XCTAssertFalse(PlayerViewModel.MediaFrameSnapshot.isAheadOfPlayback(hit, time: 30.1))
        }
    }

    func testPausingAfterPlayingSeekReleasesFutureCacheHit() {
        let generation = PlaybackGeneration(seek: 4, loop: 1)
        var hit = MediaFrameMetadata(pts: 8.1, loadID: 2, generation: generation, path: .cache)
        hit.playingSeekTime = 8
        var fallback = PlayerViewModel.MasterSeekFallback()
        XCTAssertTrue(fallback.shouldHold(hit, loadID: 2, generation: generation,
                                          forwardPlayback: true, time: -1, target: 100))
        for target in [100.0, 100.033, 101] {
            XCTAssertFalse(fallback.shouldHold(hit, loadID: 2, generation: generation,
                                               forwardPlayback: false, time: -1, target: target))
        }
    }

    func testSeekAndLoopGapsHoldOnlyOneSharedPresentationTarget() {
        let old = MediaFrameMetadata(pts: 20, loadID: 2, generation: .init(seek: 3, loop: 1), path: .queue)
        var fallback = PlayerViewModel.MasterSeekFallback()
        for generation in [PlaybackGeneration(seek: 4, loop: 1), PlaybackGeneration(seek: 4, loop: 2)] {
            let target = 100 + Double(generation.loop)
            for _ in 0..<2 { // Preview and fullscreen at the same vsync.
                XCTAssertTrue(fallback.shouldHold(old, loadID: 2, generation: generation,
                                                  forwardPlayback: true, time: -1, target: target))
            }
            for offset in [1.0 / 60, 1.0 / 30, 0.5] {
                XCTAssertFalse(fallback.shouldHold(old, loadID: 2, generation: generation,
                                                   forwardPlayback: true, time: 0, target: target + offset))
            }
        }
    }

    func testUnrelatedMediaAndMissingFirstImageDoNotHoldMaster() {
        let old = MediaFrameMetadata(pts: 20, loadID: 2, generation: .init(), path: .queue)
        var fallback = PlayerViewModel.MasterSeekFallback()
        for frame: MediaFrameMetadata? in [old, nil] {
            XCTAssertFalse(fallback.shouldHold(frame, loadID: 3, generation: .init(seek: 1),
                                               forwardPlayback: true, time: -1, target: 100))
        }
    }

    @MainActor
    func testPlayingSeekImmediatelyFollowedByPauseClearsForwardPlayback() async throws {
        try XCTSkipIf(NSScreen.screens.isEmpty, "The player requires a display link for output")
        let settings = AppSettingsSnapshot(normalizeAudio: false, masterTempo: false,
            selectedOutputDeviceID: nil, frameCacheMB: 32, timelinePreviewCacheMB: 500)
        let player = FFmpegInProcessPlayer(loadID: 2, settingsSnapshot: settings)
        defer { player.cleanup() }
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Fixtures/core-blue-silent.mp4")
        try await player.loadVideo(url: url)
        player.play()
        XCTAssertTrue(player.seek(toNormalized: 0.25))
        let target = CACurrentMediaTime() + 1.0 / 60
        XCTAssertTrue(player.queuedFrame(for: target).forwardPlayback)
        player.pause()
        XCTAssertFalse(player.queuedFrame(for: target).forwardPlayback)
    }
}
