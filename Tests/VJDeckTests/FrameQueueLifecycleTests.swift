import CoreVideo
import XCTest

final class FrameQueueLifecycleTests: XCTestCase {
    private func frame(_ pts: Double) throws -> DecodedFrame {
        var pixelBuffer: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(nil, 4, 4, kCVPixelFormatType_32BGRA, nil, &pixelBuffer), kCVReturnSuccess)
        return DecodedFrame(pixelBuffer: try XCTUnwrap(pixelBuffer), pts: pts)
    }

    func testFIFOFullWrapFlushAndResize() throws {
        let queue = FrameQueue(capacity: 4)
        XCTAssertTrue(queue.isEmpty)
        for pts in 0..<4 { XCTAssertTrue(queue.enqueue(try frame(Double(pts)))) }
        XCTAssertTrue(queue.isFull)
        XCTAssertFalse(queue.enqueue(try frame(4)))
        XCTAssertEqual(queue.count, 4)
        XCTAssertEqual(queue.peek()?.pts, 0)
        XCTAssertEqual(queue.dequeue()?.pts, 0)
        XCTAssertEqual(queue.dequeue()?.pts, 1)
        XCTAssertTrue(queue.enqueue(try frame(4)))
        XCTAssertTrue(queue.enqueue(try frame(5)))
        XCTAssertEqual((0..<4).compactMap { _ in queue.dequeue()?.pts }, [2, 3, 4, 5])
        XCTAssertNil(queue.dequeue())

        XCTAssertTrue(queue.enqueue(try frame(6)))
        queue.flush()
        XCTAssertTrue(queue.isEmpty)
        XCTAssertNil(queue.peek())
        XCTAssertTrue(queue.enqueue(try frame(7)))
        queue.resize(capacity: 2)
        XCTAssertEqual(queue.capacity, 4)
        XCTAssertTrue(queue.isEmpty)
        XCTAssertTrue(queue.enqueue(try frame(8)))
        XCTAssertEqual(queue.dequeue()?.pts, 8)
    }

    func testPresentationBoundaryDropsLateFramesAndRetainsFutureFrame() throws {
        let queue = FrameQueue(capacity: 4)
        for pts in [1.0, 1.01, 1.02] { XCTAssertTrue(queue.enqueue(try frame(pts))) }
        XCTAssertNil(queue.dequeueUpTo(pts: 0.997))
        XCTAssertEqual(queue.count, 3)
        XCTAssertEqual(queue.dequeueUpTo(pts: 0.998)?.pts, 1.0)
        XCTAssertEqual(queue.peek()?.pts, 1.01)
        XCTAssertEqual(queue.dequeueUpTo(pts: 1.018)?.pts, 1.02)
        XCTAssertTrue(queue.isEmpty)
    }

    func testReusedSampleKeepsSeparateLoadSeekAndLoopIdentities() throws {
        let queue = FrameQueue(capacity: 4)
        let sample = try frame(0.5)
        // Reuse the very same CVPixelBuffer across a seek, a loop and a reload.
        // A renderer can still be holding the first sample when the queue resets.
        let passes: [(Int, UInt64, UInt64)] = [(7, 1, 0), (7, 2, 0), (7, 2, 1), (8, 0, 0)]
        var held: [DecodedFrame] = []
        for (load, seek, loop) in passes {
            let generation = PlaybackGeneration(seek: seek, loop: loop)
            XCTAssertTrue(queue.enqueue(sample.tagged(loadID: load, generation: generation, path: .cacheQueue)))
            held.append(try XCTUnwrap(queue.peek()))
            queue.flush()
        }
        for (frame, pass) in zip(held, passes) {
            XCTAssertTrue(frame.pixelBuffer === sample.pixelBuffer)
            let metadata = try XCTUnwrap(frame.metadata)
            XCTAssertEqual(metadata.loadID, pass.0)
            XCTAssertEqual(metadata.seekGeneration, pass.1)
            XCTAssertEqual(metadata.loopGeneration, pass.2)
            XCTAssertEqual(metadata.path, .cacheQueue)
            XCTAssertEqual(metadata.pts, sample.pts)
        }
    }

    func testLatePresentationPreservesSelectedSamplePTSAndSource() throws {
        let queue = FrameQueue(capacity: 4)
        let generation = PlaybackGeneration(seek: 3, loop: 4)
        let late = try frame(0.95).tagged(loadID: 2, generation: generation, path: .cacheQueue)
        let current = try frame(1.0).tagged(loadID: 2, generation: generation, path: .queue)
        let future = try frame(1.05).tagged(loadID: 2, generation: generation, path: .queue)
        for frame in [late, current, future] { XCTAssertTrue(queue.enqueue(frame)) }

        let selected = try XCTUnwrap(queue.dequeueUpTo(pts: 1.016))
        XCTAssertTrue(selected.pixelBuffer === current.pixelBuffer)
        let metadata = try XCTUnwrap(selected.metadata)
        XCTAssertEqual(metadata.pts, 1.0)
        XCTAssertEqual(metadata.path, .queue)
        XCTAssertEqual(metadata.generation, generation)
        XCTAssertEqual(queue.peek()?.metadata, future.metadata)
    }

    func testCacheDisplaySamplePairsNearestBufferWithItsOriginalPTS() throws {
        let cache = BidirectionalFrameCache()
        let before = try frame(2.0)
        let after = try frame(2.03)
        for frame in [before, after] {
            cache.insert(CachedFrame(pixelBuffer: frame.pixelBuffer, pts: frame.pts))
        }
        let hit = try XCTUnwrap(cache.displaySample(nearPTS: 2.02, tolerance: 0.025))
        XCTAssertTrue(hit.pixelBuffer === after.pixelBuffer)
        XCTAssertEqual(hit.pts, after.pts)
        XCTAssertNil(cache.displaySample(nearPTS: 2.02, tolerance: 0.005))
    }

    func testSortedCacheRejectsDuplicatesAndEvictsFarthestFromPlayback() {
        let cache = BidirectionalFrameCache()
        cache.resize(byteBudget: 4 * 1024 * 1024)
        cache.updatePosition(10)
        let bytes = [UInt8](repeating: 0, count: 3 * 1024 * 1024)
        for pts in [20.0, 10.0, 0.0] {
            cache.insert(CachedFrame(nv12Data: bytes, pts: pts, width: 4, height: 4))
        }
        XCTAssertEqual(cache.frameCount, 1)
        XCTAssertEqual(cache.currentBytes, bytes.count)
        XCTAssertEqual(cache.frame(nearPTS: 10)?.pts, 10)
        XCTAssertNil(cache.frame(nearPTS: 0))
        cache.insert(CachedFrame(nv12Data: bytes, pts: 10.0005, width: 4, height: 4))
        XCTAssertEqual(cache.frameCount, 1)
        cache.flush()
        XCTAssertEqual(cache.currentBytes, 0)
        XCTAssertNil(cache.range)
    }

    func testOversizedSingleFrameAndOrderedRangeAfterOutOfOrderInsert() {
        let cache = BidirectionalFrameCache()
        cache.resize(byteBudget: 4 * 1024 * 1024)
        let large = CachedFrame(nv12Data: [UInt8](repeating: 0, count: 5 * 1024 * 1024), pts: 4, width: 4, height: 4)
        cache.insert(large)
        XCTAssertEqual(cache.frameCount, 1)
        XCTAssertEqual(cache.currentBytes, large.byteSize)
        cache.flush()
        for pts in [3.0, 1.0, 2.0] {
            cache.insert(CachedFrame(nv12Data: [0], pts: pts, width: 4, height: 4))
        }
        XCTAssertEqual(cache.framesInRange(from: 1.5, to: 3).map(\.pts), [2, 3])
        XCTAssertEqual(cache.range?.start, 1)
        XCTAssertEqual(cache.range?.end, 3)
    }
}
