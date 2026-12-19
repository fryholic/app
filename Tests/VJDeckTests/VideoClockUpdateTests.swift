import Combine
import CoreMedia
import XCTest

@MainActor
final class VideoClockUpdateTests: XCTestCase {
    private func waitUntil(_ condition: () -> Bool) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(3))
        while !condition() && clock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(condition())
    }

    private func loadSilentDeck(_ model: PlayerViewModel) async throws -> Int {
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Fixtures/core-long-silent.mp4")
        XCTAssertTrue(model.loadVideo(url: fixture, displayTitle: "Clock test"))
        try await waitUntil { model.isVideoLoaded && model.currentLoadCompletionForTesting?.isComplete == true }
        return try XCTUnwrap(model.expectedLoadIDForTesting)
    }

    func testBusyMainActorAppliesOnlyTheNewestValidTime() async throws {
        let model = PlayerViewModel()
        defer { model.cleanup() }
        let id = try await loadSilentDeck(model)
        var updates = 0
        let subscription = model.playbackClock.objectWillChange.sink { updates += 1 }
        defer { subscription.cancel() }

        // No suspension in this burst: the queued main-actor work cannot run.
        for tick in 1...120 {
            model.playerDidUpdateTime(CMTime(value: Int64(tick), timescale: 60), loadID: id)
        }
        model.playerDidUpdateTime(.invalid, loadID: id)
        model.playerDidUpdateTime(.zero, loadID: id - 1)
        XCTAssertEqual(updates, 0)
        try await waitUntil { model.currentTimeSeconds == 2 }
        XCTAssertEqual(updates, 1)

        model.playerDidUpdateTime(CMTime(value: 3, timescale: 1), loadID: id)
        try await waitUntil { model.currentTimeSeconds == 3 }
        XCTAssertEqual(updates, 2)
    }

    func testPauseSeekAndUnloadSupersedeQueuedCallbacks() async throws {
        let model = PlayerViewModel()
        defer { model.cleanup() }
        let id = try await loadSilentDeck(model)
        var obsoletePlayEvents = 0
        let subscription = model.$playbackState.sink { if $0 == .playing { obsoletePlayEvents += 1 } }
        defer { subscription.cancel() }

        model.playerDidChangeState(.playing, loadID: id)
        model.playerDidUpdateTime(CMTime(value: 1, timescale: 1), loadID: id)
        model.pause()
        XCTAssertEqual(model.currentTimeSeconds, 1)
        XCTAssertTrue(model.seek(toNormalized: 0.5))
        XCTAssertEqual(model.normalizedPosition, 0.5, accuracy: 1e-6)
        await Task.yield()
        XCTAssertEqual(model.normalizedPosition, 0.5, accuracy: 1e-6)
        XCTAssertEqual(obsoletePlayEvents, 0)
        XCTAssertEqual(model.playbackState, .paused)

        model.playerDidUpdateTime(CMTime(value: 4, timescale: 1), loadID: id)
        XCTAssertTrue(model.unloadVideo())
        model.playerDidUpdateTime(CMTime(value: 5, timescale: 1), loadID: id)
        try await waitUntil { model.currentLoadCompletionForTesting?.isComplete == true }
        XCTAssertEqual(model.currentTimeSeconds, 0)
    }
}
