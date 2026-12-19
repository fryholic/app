import XCTest

final class PCMAudioEngineTests: XCTestCase {
    private func engine(sampleCount: Int = 1_000_000, looping: Bool = false) -> PCMAudioEngine {
        let player = PCMAudioEngine()
        player.prepareOffline(samples: [Float](repeating: 0.25, count: sampleCount), looping: looping)
        player.setMasterTempo(true)
        player.play()
        return player
    }

    func testSustainedMasterTempoRatesStayWithinOneInputSample() {
        for rate: Float in [0.8, 1.0, 1.01, 1.2] {
            let player = engine()
            player.setRate(rate)
            var output: [Float] = []
            for _ in 0..<1_000 {
                output = player.renderOffline(frameCount: 512)
            }
            let expected = 512_000 * Double(rate)
            XCTAssertLessThan(abs(player.offlinePositionSamples - expected), 1,
                              "rate \(rate) must not drift by a sample over 1,000 callbacks")
            XCTAssertTrue(output.contains { abs($0) > 0.05 }, "rate \(rate) produced no audio")
        }
    }

    func testStretchReentryAndPauseDiscardOldFraction() {
        let player = engine()
        player.setRate(1.01)
        for _ in 0..<3 { _ = player.renderOffline(frameCount: 128) }
        XCTAssertEqual(player.offlinePositionSamples, 387)

        player.setMasterTempo(false)
        _ = player.renderOffline(frameCount: 128)
        let normalPosition = player.offlinePositionSamples
        XCTAssertEqual(normalPosition, 387 + 128 * Double(Float(1.01)), accuracy: 0.001)

        player.setMasterTempo(true)
        _ = player.renderOffline(frameCount: 128)
        XCTAssertEqual(player.offlinePositionSamples, normalPosition + 129, accuracy: 0.001)

        player.pause()
        let pausedPosition = player.offlinePositionSamples
        XCTAssertFalse(player.isPlaying)
        XCTAssertTrue(player.renderOffline(frameCount: 128).allSatisfy { $0 == 0 })
        XCTAssertEqual(player.offlinePositionSamples, pausedPosition)
        player.play()
        _ = player.renderOffline(frameCount: 128)
        XCTAssertEqual(player.offlinePositionSamples, pausedPosition + 129, accuracy: 0.001)
    }

    func testCallbackSizeAndRateChangesCarryFractionAcrossCalls() {
        let player = engine()
        let frameCounts = [64, 127, 512, 1024, 255, 511]
        let rates: [Float] = [0.8, 1.01, 1.2, 0.93, 1.0, 1.07]
        var requestedInput = 0.0
        for callback in 0..<600 {
            let frames = frameCounts[callback % frameCounts.count]
            let rate = rates[(callback / 3) % rates.count]
            player.setRate(rate)
            let output = player.renderOffline(frameCount: frames)
            requestedInput += Double(frames) * Double(rate)
            XCTAssertEqual(output.count, frames)
            XCTAssertLessThan(abs(player.offlinePositionSamples - requestedInput), 1,
                              "callback \(callback) lost fractional input")
        }
    }

    func testSeekScratchStopLoadAndLoopResetFractionalInput() {
        let player = engine()
        player.setRate(1.01)
        for _ in 0..<3 { _ = player.renderOffline(frameCount: 128) }
        XCTAssertEqual(player.offlinePositionSamples, 387)

        let target = 5_000.0
        player.seek(to: target / 44_100)
        _ = player.renderOffline(frameCount: 128)
        XCTAssertEqual(player.offlinePositionSamples, target + 129, accuracy: 0.001)

        for _ in 0..<2 { _ = player.renderOffline(frameCount: 128) }
        player.startScratch(initialDisplacementSeconds: 0.02)
        _ = player.renderOffline(frameCount: 128)
        player.endScratch()
        let scratchEnd = player.offlinePositionSamples
        _ = player.renderOffline(frameCount: 128)
        XCTAssertEqual(player.offlinePositionSamples, scratchEnd + 129, accuracy: 0.001)

        player.stop()
        XCTAssertEqual(player.offlinePositionSamples, 0)
        player.play()
        _ = player.renderOffline(frameCount: 128)
        XCTAssertEqual(player.offlinePositionSamples, 129)

        player.prepareOffline(samples: [Float](repeating: 0.25, count: 1_000))
        _ = player.renderOffline(frameCount: 128)
        XCTAssertEqual(player.offlinePositionSamples, 129)

        let looped = engine(sampleCount: 258, looping: true)
        looped.setRate(1.01)
        _ = looped.renderOffline(frameCount: 256)
        XCTAssertEqual(looped.offlinePositionSamples, 0)
        _ = looped.renderOffline(frameCount: 256)
        XCTAssertEqual(looped.offlinePositionSamples, 0)
    }

    func testNormalPlaybackReverseAndSilentTailRemainUsable() {
        let player = engine(sampleCount: 4_096)
        player.setMasterTempo(false)
        player.setRate(1.01)
        let forward = player.renderOffline(frameCount: 128)
        XCTAssertEqual(player.offlinePositionSamples, 128 * Double(Float(1.01)), accuracy: 0.001)
        XCTAssertEqual(forward[64], 0.25, accuracy: 0.001)

        player.seek(to: 2_000 / 44_100)
        player.setRate(-1)
        let reverse = player.renderOffline(frameCount: 128)
        XCTAssertEqual(player.offlinePositionSamples, 1_872, accuracy: 0.001)
        XCTAssertEqual(reverse[64], 0.25, accuracy: 0.001)

        player.seek(to: 5_000 / 44_100)
        player.setRate(1)
        XCTAssertTrue(player.renderOffline(frameCount: 128).allSatisfy { $0 == 0 })
        XCTAssertEqual(player.offlinePositionSamples, 5_128, accuracy: 0.001)
    }

    func testPlayableEndSilencesAudioPastTheOutPointWhileTheClockAdvances() {
        let player = engine(sampleCount: 4_096)
        player.setMasterTempo(false)
        player.setRate(1)
        player.setPlayableEnd(seconds: 1_000 / 44_100)
        player.seek(to: 900 / 44_100)
        let output = player.renderOffline(frameCount: 200)
        XCTAssertTrue(output[..<98].allSatisfy { abs($0 - 0.25) < 0.001 })
        XCTAssertTrue(output[102...].allSatisfy { $0 == 0 })
        XCTAssertEqual(player.offlinePositionSamples, 1_100, accuracy: 1)

        player.setPlayableEnd(seconds: nil)
        XCTAssertTrue(player.renderOffline(frameCount: 128).allSatisfy { abs($0 - 0.25) < 0.001 })
    }

    func testDeviceLatencyUsesHardwareRateAndSumsWithoutOverflow() {
        func latency(_ frames: [UInt32], _ rate: Double) -> Double {
            PCMAudioEngine.latencySeconds(frames: frames, deviceSampleRate: rate, fallbackSampleRate: 44_100)
        }
        XCTAssertEqual(latency([24, 16, 256, 32], 96_000), 328.0 / 96_000, accuracy: 1e-12)
        XCTAssertEqual(latency([512], 48_000), 512.0 / 48_000, accuracy: 1e-12)
        XCTAssertEqual(latency([5_332], 16_000), 0.33325, accuracy: 1e-12)
        for rate in [0.0, -1.0, .nan, .infinity] {
            XCTAssertEqual(latency([441], rate), 0.01, accuracy: 1e-12)
        }
        XCTAssertEqual(latency([.max, .max], 44_100), 2 * Double(UInt32.max) / 44_100, accuracy: 1e-9)
    }

    func testVideoTimeTracksVsyncAtDeckRateAndHoldsWhenCallbacksStall() {
        let player = engine()
        player.setMasterTempo(false)
        player.setRate(1.5)
        _ = player.renderOffline(frameCount: 512)
        let first = player.videoTimeForTesting(offset: 0.001)
        let next = player.videoTimeForTesting(offset: 0.001 + 1.0 / 60)
        XCTAssertEqual(next - first, 1.5 / 60, accuracy: 1e-7)
        let rendered = 512 * 1.5 / 44_100
        XCTAssertEqual(player.currentTime, rendered, accuracy: 1e-9)
        XCTAssertEqual(player.videoTimeForTesting(offset: 5), rendered + 1.5 * 0.05, accuracy: 1e-7)
        XCTAssertEqual(player.videoTimeForTesting(offset: 5, callbackAge: 0.030), rendered, accuracy: 1e-9)
        XCTAssertEqual(player.videoFrameTime(at: .nan), rendered, accuracy: 1e-9)
        player.pause()
        XCTAssertEqual(player.currentTime, rendered, accuracy: 1e-9)
        XCTAssertEqual(player.videoTimeForTesting(offset: 1), rendered, accuracy: 1e-9)
    }

    func testVideoTimeResetsOnSeekScratchRateAndReverse() {
        let player = engine()
        player.seek(to: 1.0)
        XCTAssertEqual(player.videoFrameTime(at: 1e10), 1, accuracy: 1e-9)
        _ = player.renderOffline(frameCount: 512)
        player.setRate(1.25)
        XCTAssertEqual(player.videoTimeForTesting(offset: 0.04), player.currentTime, accuracy: 1e-9)
        player.startScratch()
        player.updateScratch(seconds: 0.3)
        XCTAssertEqual(player.videoFrameTime(at: 1e10), 0.3, accuracy: 1e-9)
        player.endScratch()
        XCTAssertEqual(player.videoFrameTime(at: 1e10), 0.3, accuracy: 1e-9)
        _ = player.renderOffline(frameCount: 512)
        player.seek(to: 0.8)
        XCTAssertEqual(player.videoTimeForTesting(offset: 0.05), 0.8, accuracy: 1e-9)
        player.setRate(-1)
        _ = player.renderOffline(frameCount: 512)
        XCTAssertEqual(player.videoTimeForTesting(offset: 0.05), 0.8 - 512.0 / 44_100, accuracy: 1e-9)
        player.setRate(1)
        XCTAssertEqual(player.videoTimeForTesting(offset: 0.05), player.currentTime, accuracy: 1e-9)
    }

    func testVideoClockWrapsAndDropsAnchorWhenLoopChanges() {
        let player = engine(sampleCount: 441, looping: true)
        player.setMasterTempo(false)
        _ = player.renderOffline(frameCount: 128)
        XCTAssertEqual(player.videoTimeForTesting(offset: 0.021), 0.001, accuracy: 1e-7)
        player.isLooping = false
        XCTAssertEqual(player.videoTimeForTesting(offset: 0.021), 128 / 44_100.0, accuracy: 1e-9)
        _ = player.renderOffline(frameCount: 128)
        player.setPlayableEnd(seconds: 0.009)
        XCTAssertEqual(player.videoTimeForTesting(offset: 0.021), 256 / 44_100.0, accuracy: 1e-9)
    }

    func testDeviceDelayFreezesUntilTheFirstAudibleSampleWithAndWithoutMasterTempo() {
        for enabled in [false, true] {
            let player = engine()
            player.setMasterTempo(enabled)
            player.setOutputLatencyForTesting(0.020)
            player.setRate(1.25)
            player.seek(to: 0.75)
            _ = player.renderOffline(frameCount: 512)
            XCTAssertEqual(player.videoTimeForTesting(offset: 0.010), 0.75, accuracy: 1e-9)
            XCTAssertEqual(player.videoTimeForTesting(offset: 0.040), 0.775, accuracy: 1e-7)
        }
    }

    func testMasterTempoPrimesAtCueAndFollowsAChangedRate() {
        // A 4 ms Hann-windowed tone centred at 1 s. Measure the energy centre
        // of the output rather than just checking the input read cursor.
        var samples = [Float](repeating: 0, count: 88_200)
        for i in -88...88 {
            let envelope = 0.5 + 0.5 * cos(Double.pi * Double(i) / 88)
            samples[44_100 + i] = Float(envelope * sin(2 * Double.pi * 1000 * Double(i) / 44_100))
        }
        for rate: Float in [1.0, 1.2] {
            let player = PCMAudioEngine()
            player.prepareOffline(samples: samples)
            player.setMasterTempo(true)
            player.setRate(rate)
            player.seek(to: 0.99)
            player.play()
            var energy = 0.0, weighted = 0.0
            for block in 0..<8 {
                for (frame, value) in player.renderOffline(frameCount: 512).enumerated() {
                    energy += Double(value * value)
                    weighted += Double(value * value) * Double(block * 512 + frame)
                }
            }
            XCTAssertGreaterThan(energy, 0)
            XCTAssertEqual(weighted / energy, 441 / Double(rate), accuracy: 3)
            let before = player.currentTime
            player.setRate(rate == 1 ? 1.2 : 1)
            _ = player.renderOffline(frameCount: 128)
            XCTAssertEqual(player.currentTime - before, 128 * Double(rate) / 44_100, accuracy: 2 / 44_100.0)
        }
    }
}
