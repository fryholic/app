import AppKit
import CoreVideo
import QuartzCore
import XCTest

final class FrameQueuePeekTests: XCTestCase {
    private let pass = PlaybackGeneration(seek: 4, loop: 2)

    private func sample(_ pts: Double, load: Int = 7, in generation: PlaybackGeneration? = nil) throws -> DecodedFrame {
        var pixel: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(nil, 4, 4, kCVPixelFormatType_32BGRA, nil, &pixel), kCVReturnSuccess)
        return DecodedFrame(pixelBuffer: try XCTUnwrap(pixel), pts: pts)
            .tagged(loadID: load, generation: generation ?? pass, path: .queue)
    }

    private func peek(_ queue: FrameQueue, _ time: Double, oldest: Double = -.infinity,
                      end: Double? = nil) -> DecodedFrame? {
        queue.peekUpTo(pts: time, oldest: oldest, before: end, loadID: 7, generation: pass)
    }

    func testTwoOutputsCanReadSameDueSampleWithoutConsumingOrRetaggingDeck() throws {
        let queue = FrameQueue(capacity: 4)
        for pts in [1.0, 1.01, 1.02, 1.03] { XCTAssertTrue(queue.enqueue(try sample(pts))) }
        XCTAssertNil(peek(queue, 0.997))
        XCTAssertEqual(peek(queue, 0.998)?.pts, 1.0)
        let master = try XCTUnwrap(peek(queue, 1.018))
        let preview = try XCTUnwrap(peek(queue, 1.018))
        XCTAssertEqual(master.pts, 1.02)
        XCTAssertTrue(preview.pixelBuffer === master.pixelBuffer)
        XCTAssertEqual(master.metadata?.selection, .queue)
        XCTAssertTrue(queue.isFull)
        XCTAssertEqual(queue.peek()?.pts, 1.0)

        let deck = try XCTUnwrap(queue.dequeueUpTo(pts: 1.018))
        XCTAssertTrue(deck.pixelBuffer === master.pixelBuffer)
        XCTAssertEqual(deck.metadata?.selection, .latest)
        XCTAssertEqual(queue.count, 1)
        XCTAssertEqual(queue.peek()?.pts, 1.03)
    }

    func testDeckFirstAndMasterFirstSelectSameFrameAcrossRingWrap() throws {
        let queue = FrameQueue(capacity: 4)
        for pts in [1.0, 1.01, 1.02, 1.03] { XCTAssertTrue(queue.enqueue(try sample(pts))) }
        let masterFirst = try XCTUnwrap(peek(queue, 1.01))
        _ = queue.dequeueUpTo(pts: 1.02)
        // This is the interval between dequeuing and publishing to the view model.
        let deckFirst = try XCTUnwrap(peek(queue, 1.01))
        XCTAssertTrue(deckFirst.pixelBuffer === masterFirst.pixelBuffer)
        XCTAssertEqual(deckFirst.metadata?.selection, .history)
        XCTAssertEqual(deckFirst.metadata?.path, .queue)
        for pts in [1.04, 1.05, 1.06] { XCTAssertTrue(queue.enqueue(try sample(pts))) }
        XCTAssertEqual(peek(queue, 1.05)?.pts, 1.05)
        XCTAssertEqual(peek(queue, 1.01)?.pts, 1.01)
        _ = queue.dequeueUpTo(pts: 1.06)
        XCTAssertTrue(queue.isEmpty)
        XCTAssertNil(peek(queue, 1.03), "Only the last three dequeued samples may be retained")
        XCTAssertEqual(peek(queue, 1.04)?.pts, 1.04)
        XCTAssertEqual(peek(queue, 1.06)?.pts, 1.06)
    }

    func testBothStoragePathsRejectForeignLoadsAndOtherSeekOrLoopGenerations() throws {
        let queue = FrameQueue()
        let current = try sample(2)
        let inputs = [
            current, try sample(2.01, load: 8),
            try sample(2.02, in: PlaybackGeneration(seek: 3, loop: 2)),
            try sample(2.03, in: PlaybackGeneration(seek: 4, loop: 1))
        ]
        for input in inputs { XCTAssertTrue(queue.enqueue(input)) }
        XCTAssertTrue(try XCTUnwrap(peek(queue, 2.03)).pixelBuffer === current.pixelBuffer)
        _ = queue.dequeueUpTo(pts: 2.02)
        XCTAssertTrue(try XCTUnwrap(peek(queue, 2.03)).pixelBuffer === current.pixelBuffer)
        _ = queue.dequeueUpTo(pts: 2.03)
        XCTAssertNil(peek(queue, 2.03))
    }

    func testStalenessOutPointFlushAndResizeAlsoApplyToHistory() throws {
        let queue = FrameQueue()
        XCTAssertTrue(queue.enqueue(try sample(1.0)))
        XCTAssertTrue(queue.enqueue(try sample(1.01)))
        XCTAssertEqual(peek(queue, 1.009, end: 1.01)?.pts, 1.0)
        XCTAssertNil(peek(queue, 1.5, oldest: 1.4))
        XCTAssertNil(peek(queue, .nan))
        _ = queue.dequeueUpTo(pts: 1.0)
        XCTAssertNil(peek(queue, 1.5, oldest: 1.4))
        XCTAssertEqual(peek(queue, 1.009, end: 1.01)?.pts, 1.0)
        queue.flush()
        XCTAssertNil(peek(queue, 1.02))
        XCTAssertTrue(queue.enqueue(try sample(1.0)))
        _ = queue.dequeueUpTo(pts: 1.0)
        XCTAssertNotNil(peek(queue, 1.0))
        queue.resize(capacity: 12)
        XCTAssertNil(peek(queue, 1.0))
    }

    @MainActor
    func testSilentPlayerDoesNotOfferQueueDuringScrubPauseOrCleanup() async throws {
        try XCTSkipIf(NSScreen.screens.isEmpty, "The player requires a display link for output")
        let settings = AppSettingsSnapshot(normalizeAudio: false, masterTempo: false,
            selectedOutputDeviceID: nil, frameCacheMB: 32, timelinePreviewCacheMB: 500)
        let player = FFmpegInProcessPlayer(loadID: 7, settingsSnapshot: settings)
        defer { player.cleanup() }
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Fixtures/core-blue-silent.mp4")
        try await player.loadVideo(url: url)
        XCTAssertNil(player.pcmAudio)
        XCTAssertFalse(player.queuedFrame(for: CACurrentMediaTime()).playing)
        player.play()
        let deadline = CACurrentMediaTime() + 2
        var query = player.queuedFrame(for: CACurrentMediaTime())
        while query.frame == nil && CACurrentMediaTime() < deadline {
            try await Task.sleep(for: .milliseconds(5))
            query = player.queuedFrame(for: CACurrentMediaTime() + 1.0 / 60.0)
        }
        XCTAssertTrue(query.playing)
        let selected = try XCTUnwrap(query.frame)
        XCTAssertLessThanOrEqual(selected.pts, query.mediaTime + 0.002)
        XCTAssertEqual(selected.metadata?.loadID, 7)
        XCTAssertEqual(selected.metadata?.seekGeneration, query.seek)
        XCTAssertEqual(selected.metadata?.loopGeneration, query.loop)
        player.beginPreviewSeek()
        player.updatePreviewSeek(toSeconds: 0.25)
        let scrub = player.queuedFrame(for: CACurrentMediaTime())
        XCTAssertNil(scrub.frame)
        XCTAssertFalse(scrub.playing)
        XCTAssertGreaterThan(scrub.seek, query.seek)
        player.pause()
        XCTAssertFalse(player.queuedFrame(for: CACurrentMediaTime()).playing)
        XCTAssertNil(player.queuedFrame(for: CACurrentMediaTime() + 0.1).frame)
        player.cleanup()
        XCTAssertFalse(player.queuedFrame(for: CACurrentMediaTime()).playing)
        XCTAssertNil(player.queuedFrame(for: CACurrentMediaTime() + 0.1).frame)
    }
}

final class MasterAudioClockTests: XCTestCase {
    private let pass = PlaybackGeneration(seek: 7, loop: 1)

    private func audio(_ time: Double, rate: Double = 1, generation: UInt64 = 3,
                       revision: UInt64 = 9, advancing: Bool = true) -> PCMAudioEngine.VideoFrameClock {
        .init(time: time, rate: rate, generation: generation, revision: revision, advancing: advancing)
    }

    func testSameTargetIsStableEvenWithAnotherDisplayBetweenReads() throws {
        var clock = MasterAudioClock()
        let first = try XCTUnwrap(clock.resolve(target: 10, clock: audio(4), pass: pass))
        let second = try XCTUnwrap(clock.resolve(target: 10.016, clock: audio(4.0162), pass: pass))
        XCTAssertEqual(first, 4)
        XCTAssertEqual(second, 4.016, accuracy: 1e-10)
        XCTAssertEqual(clock.resolve(target: 10, clock: audio(4.0002), pass: pass), first)

        // A distinct, slightly earlier vsync cannot replace the forward reference.
        XCTAssertEqual(clock.resolve(target: 10.015, clock: audio(4.0156), pass: pass), 4.0156)
        XCTAssertEqual(clock.resolve(target: 10.016, clock: audio(4.0161), pass: pass), second)
        XCTAssertNil(clock.resolve(target: 9.9, clock: audio(3.9), pass: pass))
        let next = try XCTUnwrap(clock.resolve(target: 10.033, clock: audio(4.0332), pass: pass))
        XCTAssertEqual(next, 4.033, accuracy: 1e-10)
    }

    func testSmallJitterDoesNotChangeTheSampleAtABoundary() throws {
        let queue = FrameQueue()
        var buffer: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(nil, 4, 4, kCVPixelFormatType_32BGRA, nil, &buffer), kCVReturnSuccess)
        let frame = DecodedFrame(pixelBuffer: try XCTUnwrap(buffer), pts: 1)
        XCTAssertTrue(queue.enqueue(frame.tagged(loadID: 2, generation: pass, path: .queue)))
        var clock = MasterAudioClock()
        _ = clock.resolve(target: 20, clock: audio(0.9651), pass: pass)
        let raw = 0.9978
        let stable = try XCTUnwrap(clock.resolve(target: 20.033, clock: audio(raw), pass: pass))
        XCTAssertNil(queue.peekUpTo(pts: raw, oldest: 0.9, loadID: 2, generation: pass))
        let selected = try XCTUnwrap(queue.peekUpTo(pts: stable, oldest: 0.9, loadID: 2, generation: pass))
        XCTAssertEqual(selected.pts, 1)
        XCTAssertEqual(selected.metadata?.pts, 1)
        XCTAssertEqual(queue.count, 1)
    }

    func testRateProjectionAndAbsoluteDriftLimit() throws {
        var clock = MasterAudioClock()
        _ = clock.resolve(target: 10, clock: audio(4, rate: 1.5), pass: pass)
        let next = try XCTUnwrap(clock.resolve(target: 10.02, clock: audio(4.0305, rate: 1.5), pass: pass))
        XCTAssertEqual(next, 4.03, accuracy: 1e-10)
        for index in 2...500 {
            let target = 10 + 0.02 * Double(index)
            // A small sustained device clock error must eventually re-anchor.
            let raw = 4 + 0.03003 * Double(index)
            let resolved = try XCTUnwrap(clock.resolve(target: target, clock: audio(raw, rate: 1.5), pass: pass))
            XCTAssertLessThanOrEqual(abs(resolved - raw), 0.001)
        }
        XCTAssertEqual(clock.resolve(target: 20.02, clock: audio(19.05, rate: 1.5), pass: pass), 19.05)
        XCTAssertEqual(clock.resolve(target: 20.12, clock: audio(19.2005, rate: 1.5), pass: pass), 19.2005)
    }

    func testRateSeekLoopClockResetAndPauseDiscardPriorProjection() {
        var clock = MasterAudioClock()
        _ = clock.resolve(target: 5, clock: audio(1), pass: pass)
        XCTAssertEqual(clock.resolve(target: 5, clock: audio(1.0001, rate: 1.25), pass: pass), 1.0001)
        XCTAssertEqual(clock.resolve(target: 5, clock: audio(1.0002, rate: 1.25, revision: 10), pass: pass), 1.0002)
        let jump = audio(1.0003, rate: 1.25, generation: 4, revision: 10)
        XCTAssertEqual(clock.resolve(target: 5, clock: jump, pass: pass), 1.0003)
        let seek = PlaybackGeneration(seek: 8, loop: 1)
        let loop = PlaybackGeneration(seek: 8, loop: 2)
        let same = audio(1.0004, rate: 1.25, generation: 4, revision: 10)
        let wrapped = audio(1.0005, rate: 1.25, generation: 4, revision: 10)
        XCTAssertEqual(clock.resolve(target: 5, clock: same, pass: seek), 1.0004)
        XCTAssertEqual(clock.resolve(target: 5, clock: wrapped, pass: loop), 1.0005)
        clock.reset()
        XCTAssertEqual(clock.resolve(target: 5, clock: jump, pass: loop), 1.0003)
        XCTAssertNil(clock.resolve(target: .nan, clock: audio(2), pass: pass))
        XCTAssertNil(clock.resolve(target: 6, clock: audio(2, rate: 0), pass: pass))
    }

    func testInactiveAudioAnchorDoesNotExtrapolateAcrossAnAudioStall() {
        var clock = MasterAudioClock()
        _ = clock.resolve(target: 3, clock: audio(1), pass: pass)
        XCTAssertEqual(clock.resolve(target: 3.01, clock: audio(1.0105, advancing: false), pass: pass), 1.0105)
        XCTAssertEqual(clock.resolve(target: 3.02, clock: audio(1.0207), pass: pass), 1.0207)
    }

    func testPCMClockInvalidatesOnSoftSyncTempoDeviceAndPositionChanges() {
        let player = PCMAudioEngine()
        defer { player.cleanup() }
        player.prepareOffline(samples: [Float](repeating: 0.15, count: 44100))
        player.play()
        let target = CACurrentMediaTime() + 0.016
        let initial = player.videoFrameClock(at: target)
        XCTAssertFalse(initial.advancing)
        player.setRate(1.25)
        let faster = player.videoFrameClock(at: target)
        XCTAssertEqual(faster.rate, 1.25)
        XCTAssertGreaterThan(faster.revision, initial.revision)
        player.setMasterTempo(true)
        let tempo = player.videoFrameClock(at: target)
        XCTAssertGreaterThan(tempo.revision, faster.revision)
        player.setOutputLatencyForTesting(0.02)
        let device = player.videoFrameClock(at: target)
        XCTAssertGreaterThan(device.revision, tempo.revision)
        player.seek(to: 0.25)
        let seek = player.videoFrameClock(at: target)
        XCTAssertGreaterThan(seek.generation, device.generation)
        XCTAssertEqual(seek.time, 0.25, accuracy: 1e-10)
        player.pause()
        let pause = player.videoFrameClock(at: target)
        XCTAssertFalse(pause.advancing)
        XCTAssertGreaterThan(pause.generation, seek.generation)
    }
}
