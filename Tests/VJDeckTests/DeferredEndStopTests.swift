import CoreMedia
import XCTest

final class DeferredEndStopTests: XCTestCase {
    @MainActor
    private func loadedPlayer() async throws -> FFmpegInProcessPlayer {
        let settings = AppSettingsSnapshot(normalizeAudio: false, masterTempo: false,
            selectedOutputDeviceID: nil, frameCacheMB: 32, timelinePreviewCacheMB: 500)
        let player = FFmpegInProcessPlayer(loadID: 81, settingsSnapshot: settings)
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Fixtures/core-long-silent.mp4")
        player.isLooping = false
        try await player.loadVideo(url: file)
        XCTAssertTrue(player.seek(toNormalized: 0.5))
        return player
    }

    /// Run every tick and the intervening control synchronously on main. The
    /// async stop cannot run until the test explicitly drains the queue.
    @MainActor
    private func enqueueStop(_ player: FFmpegInProcessPlayer) {
        let previous = player.endStopCountForTesting
        player.play()
        player.setPlaybackRange(PlaybackRange(start: 0, end: 0.25))
        for _ in 0..<40 { player.presentFrameForTesting() }
        XCTAssertEqual(player.endStopCountForTesting, previous + 1)
        XCTAssertEqual(player.state, .playing)
        XCTAssertEqual(player.currentTime.seconds, player.duration.seconds / 4, accuracy: 0.002)
    }

    @MainActor
    private func drainMain() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    @MainActor
    func testMultipleEndTicksProduceOneStopAndReturnToInPoint() async throws {
        let player = try await loadedPlayer()
        defer { player.cleanup() }
        enqueueStop(player)
        await drainMain()
        XCTAssertEqual(player.state, .stopped)
        XCTAssertEqual(player.currentTime.seconds, 0, accuracy: 0.002)
        XCTAssertFalse(player.isDecodeThreadActiveForTesting)
    }

    @MainActor
    func testPauseBeforeDelayedStopHoldsDisplayedPosition() async throws {
        let player = try await loadedPlayer()
        defer { player.cleanup() }
        enqueueStop(player)
        let held = player.currentTime.seconds
        player.pause()
        await drainMain()
        XCTAssertEqual(player.state, .paused)
        XCTAssertEqual(player.currentTime.seconds, held, accuracy: 0.002)
        XCTAssertFalse(player.isDecodeThreadActiveForTesting)
    }

    @MainActor
    func testHotCueOrSeekBeforeDelayedStopKeepsPlaying() async throws {
        let player = try await loadedPlayer()
        defer { player.cleanup() }
        enqueueStop(player)
        XCTAssertTrue(player.seek(toNormalized: 0.05))
        await drainMain()
        XCTAssertEqual(player.state, .playing)
        XCTAssertTrue(player.isDecodeThreadActiveForTesting)
        XCTAssertGreaterThanOrEqual(player.currentTime.seconds, player.duration.seconds * 0.05 - 0.002)
        XCTAssertLessThan(player.currentTime.seconds, player.duration.seconds / 4)
    }

    @MainActor
    func testPreviewSeekCancelsPendingEndStopBeforePositionChanges() async throws {
        let player = try await loadedPlayer()
        defer { player.cleanup() }
        enqueueStop(player)
        player.beginPreviewSeek()
        await drainMain()
        XCTAssertEqual(player.state, .playing)
        XCTAssertTrue(player.endPreviewSeek(toSeconds: 0.125))
        await drainMain()
        XCTAssertEqual(player.state, .playing)
        XCTAssertTrue(player.isDecodeThreadActiveForTesting)
    }

    @MainActor
    func testExtendingOutPointBeforeStopPreservesDecoder() async throws {
        let player = try await loadedPlayer()
        defer { player.cleanup() }
        enqueueStop(player)
        player.setPlaybackRange(nil)
        await drainMain()
        player.presentFrameForTesting()
        XCTAssertEqual(player.state, .playing)
        XCTAssertTrue(player.isDecodeThreadActiveForTesting)
        XCTAssertGreaterThanOrEqual(player.currentTime.seconds, player.duration.seconds / 2 - 0.002)
    }

    @MainActor
    func testEnablingLoopBeforeStopStartsANewPass() async throws {
        let player = try await loadedPlayer()
        defer { player.cleanup() }
        enqueueStop(player)
        player.isLooping = true
        await drainMain()
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(3))
        while player.completedLoopCountForTesting == 0 && clock.now < deadline {
            player.presentFrameForTesting()
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertGreaterThan(player.completedLoopCountForTesting, 0)
        XCTAssertTrue(player.isDecodeThreadActiveForTesting)
        XCTAssertEqual(player.state, .playing)
    }

    @MainActor
    func testCleanupBeforeStopDiscardsRetiredRequest() async throws {
        let player = try await loadedPlayer()
        enqueueStop(player)
        let held = player.currentTime.seconds
        player.cleanup()
        let starts = player.workerThreadStartCountForTesting
        await drainMain()
        XCTAssertEqual(player.currentTime.seconds, held, accuracy: 0.002)
        XCTAssertEqual(player.workerThreadStartCountForTesting, starts)
        XCTAssertFalse(player.isDecodeThreadActiveForTesting)
    }
}
