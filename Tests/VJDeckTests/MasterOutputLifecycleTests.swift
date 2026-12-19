import CoreVideo
import Metal
import QuartzCore
import XCTest

final class MasterOutputLifecycleTests: XCTestCase {
    private func renderer() throws -> MasterMixerRenderer {
        guard let renderer = MasterMixerRenderer() else {
            throw XCTSkip("Metal device or test shader library is unavailable")
        }
        return renderer
    }

    private func texture(_ bgra: [UInt8], on device: MTLDevice) throws -> MTLTexture {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: 2, height: 2, mipmapped: false
        )
        descriptor.usage = [.shaderRead]
        let texture = try XCTUnwrap(device.makeTexture(descriptor: descriptor))
        let pixels = Array(repeating: bgra, count: 4).flatMap { $0 }
        texture.replace(region: MTLRegionMake2D(0, 0, 2, 2), mipmapLevel: 0, withBytes: pixels, bytesPerRow: 8)
        return texture
    }

    private func render(
        _ renderer: MasterMixerRenderer,
        session: UInt64,
        a: MTLTexture?, b: MTLTexture?,
        crossfade: Float, opacity: Float = 1
    ) throws -> [UInt8] {
        let layer = CAMetalLayer()
        layer.device = renderer.device
        layer.pixelFormat = .bgra8Unorm
        layer.drawableSize = CGSize(width: 2, height: 2)
        guard let drawable = layer.nextDrawable() else {
            throw XCTSkip("Offscreen CAMetalLayer drawable is unavailable")
        }
        let (commandBuffer, texture) = try XCTUnwrap(renderer.renderBlended(
            renderSessionID: session,
            pixelBufferA: nil, pixelBufferB: nil,
            syphonTextureA: a, syphonTextureB: b,
            crossfade: crossfade, blendMode: 1, opacity: opacity,
            toDrawable: drawable, viewSize: CGSize(width: 2, height: 2)
        ))
        if texture.storageMode == .managed {
            // Refresh the CPU copy of the Metal texture before reading its pixels.
            let blit = try XCTUnwrap(commandBuffer.makeBlitCommandEncoder())
            blit.synchronize(resource: texture)
            blit.endEncoding()
        }
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()
        XCTAssertEqual(commandBuffer.status, .completed)
        var bytes = [UInt8](repeating: 0, count: 16)
        texture.getBytes(&bytes, bytesPerRow: 8, from: MTLRegionMake2D(0, 0, 2, 2), mipmapLevel: 0)
        return Array(bytes[0..<4])
    }

    func testSessionReplacementInvalidatesOldAndKeepsNewSession() throws {
        let renderer = try renderer()
        let first = renderer.activate()
        let second = renderer.activate()
        XCTAssertNotEqual(first, second)
        renderer.deactivate(renderSessionID: first)
        let red = try texture([0, 0, 255, 255], on: renderer.device)
        let blue = try texture([255, 0, 0, 255], on: renderer.device)
        let pixel = try render(renderer, session: second, a: red, b: blue, crossfade: 0)
        XCTAssertGreaterThan(pixel[2], 245)
        XCTAssertLessThan(pixel[0], 10)
        renderer.deactivate(renderSessionID: second)
        let layer = CAMetalLayer()
        layer.device = renderer.device
        layer.pixelFormat = .bgra8Unorm
        layer.drawableSize = CGSize(width: 2, height: 2)
        if let drawable = layer.nextDrawable() {
            XCTAssertNil(renderer.renderBlended(
                renderSessionID: second,
                pixelBufferA: nil, pixelBufferB: nil,
                syphonTextureA: red, syphonTextureB: blue,
                crossfade: 0, toDrawable: drawable, viewSize: CGSize(width: 2, height: 2)
            ))
        }
    }

    func testBlendEndpointsMissingDeckAndOpacity() throws {
        let renderer = try renderer()
        let session = renderer.activate()
        defer { renderer.deactivate(renderSessionID: session) }
        let red = try texture([0, 0, 255, 255], on: renderer.device)
        let blue = try texture([255, 0, 0, 255], on: renderer.device)
        let a = try render(renderer, session: session, a: red, b: blue, crossfade: 0)
        XCTAssertGreaterThan(a[2], 245)
        XCTAssertLessThan(a[0], 10)
        let b = try render(renderer, session: session, a: red, b: blue, crossfade: 1)
        XCTAssertGreaterThan(b[0], 245)
        XCTAssertLessThan(b[2], 10)
        let middle = try render(renderer, session: session, a: red, b: blue, crossfade: 0.5)
        XCTAssertGreaterThan(middle[0], 100)
        XCTAssertGreaterThan(middle[2], 100)
        XCTAssertLessThan(middle[0], 155)
        XCTAssertLessThan(middle[2], 155)
        let absent = try render(renderer, session: session, a: nil, b: blue, crossfade: 0)
        XCTAssertEqual(Array(absent[0...2]), [0, 0, 0])
        let transparent = try render(renderer, session: session, a: red, b: blue, crossfade: 0.5, opacity: 0)
        XCTAssertEqual(Array(transparent[0...2]), [0, 0, 0])
    }

    // MARK: - Sharing between preview and fullscreen

    private struct Request {
        var a: CVPixelBuffer?
        var b: CVPixelBuffer?
        var metadataA: MediaFrameMetadata?
        var metadataB: MediaFrameMetadata?
        var external: MTLTexture?
        var target = 10.0
        var period = 1.0 / 60
        var transform = MediaRenderTransform.identity
        var crossfade: Float = 0.5
        var opacity: Float = 1
        var side = 4
    }

    private struct Draw {
        let command: MTLCommandBuffer
        let serial: UInt64
        let shared: Bool
        let readback: MTLBuffer

        func pixel() -> [UInt8] {
            command.waitUntilCompleted()
            XCTAssertEqual(command.status, .completed)
            let bytes = readback.contents().assumingMemoryBound(to: UInt8.self)
            return [bytes[0], bytes[1], bytes[2], bytes[3]]
        }
    }

    private func frame(_ bgra: [UInt8]) throws -> CVPixelBuffer {
        let attributes: [CFString: Any] = [
            kCVPixelBufferMetalCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary
        ]
        var buffer: CVPixelBuffer?
        let result = CVPixelBufferCreate(nil, 4, 4, kCVPixelFormatType_32BGRA, attributes as CFDictionary, &buffer)
        XCTAssertEqual(result, kCVReturnSuccess)
        let frame = try XCTUnwrap(buffer)
        XCTAssertEqual(CVPixelBufferLockBaseAddress(frame, []), kCVReturnSuccess)
        defer { CVPixelBufferUnlockBaseAddress(frame, []) }
        let bytes = try XCTUnwrap(CVPixelBufferGetBaseAddress(frame)).assumingMemoryBound(to: UInt8.self)
        for row in 0..<4 {
            for x in 0..<16 { bytes[row * CVPixelBufferGetBytesPerRow(frame) + x] = bgra[x % 4] }
        }
        return frame
    }

    private func tag(pts: Double = 1, load: Int = 1, seek: UInt64 = 0, loop: UInt64 = 0) -> MediaFrameMetadata {
        MediaFrameMetadata(pts: pts, loadID: load, generation: PlaybackGeneration(seek: seek, loop: loop), path: .queue)
    }

    private func encode(_ mixer: MasterMixerRenderer, _ session: UInt64, _ request: Request) throws -> Draw? {
        let size = CGSize(width: request.side, height: request.side)
        let layer = CAMetalLayer()
        layer.device = mixer.device
        layer.pixelFormat = .bgra8Unorm
        layer.framebufferOnly = false
        layer.drawableSize = size
        guard let drawable = layer.nextDrawable() else { throw XCTSkip("Offscreen drawable is unavailable") }
        let readback = try XCTUnwrap(mixer.device.makeBuffer(length: 256, options: .storageModeShared))
        var result: (serial: UInt64, shared: Bool)?
        guard let (command, _) = mixer.renderBlended(
            renderSessionID: session, pixelBufferA: request.a, pixelBufferB: request.b,
            syphonTextureA: request.external, transformA: request.transform,
            crossfade: request.crossfade, blendMode: 1, opacity: request.opacity,
            targetTimestamp: request.target, period: request.period,
            metadataA: request.metadataA, metadataB: request.metadataB,
            didCompose: { result = ($0, $1) }, toDrawable: drawable, viewSize: size
        ) else { return nil }

        // Read each actual drawable, not just the mix texture returned to Syphon.
        let blit = try XCTUnwrap(command.makeBlitCommandEncoder())
        blit.copy(from: drawable.texture, sourceSlice: 0, sourceLevel: 0,
                  sourceOrigin: MTLOrigin(x: 1, y: 1, z: 0), sourceSize: MTLSize(width: 1, height: 1, depth: 1),
                  to: readback, destinationOffset: 0, destinationBytesPerRow: 256, destinationBytesPerImage: 256)
        blit.endEncoding()
        let report = try XCTUnwrap(result)
        return Draw(command: command, serial: report.serial, shared: report.shared, readback: readback)
    }

    private func draw(_ mixer: MasterMixerRenderer, _ session: UInt64, _ request: Request) throws -> Draw {
        let drawn = try XCTUnwrap(encode(mixer, session, request))
        drawn.command.commit()
        return drawn
    }

    func testMatchingTargetsShareOneMixInEitherCallbackOrder() throws {
        let mixer = try renderer()
        let preview = mixer.activate()
        let output = mixer.activate(isOutput: true)
        defer { [preview, output].forEach { mixer.deactivate(renderSessionID: $0) } }
        var request = Request(a: try frame([0, 0, 255, 255]), b: try frame([255, 0, 0, 255]),
                              metadataA: tag(), metadataB: tag(load: 2))
        let first = try XCTUnwrap(encode(mixer, preview, request))
        // Two views can see the same sample before and after the deck drains
        // its queue. The selection path is diagnostic, not an image change.
        request.metadataA?.selection = .history
        let second = try XCTUnwrap(encode(mixer, output, request))
        XCTAssertFalse(first.shared)
        XCTAssertTrue(second.shared)
        XCTAssertEqual(first.serial, second.serial)
        // The renderer must reserve the producer's queue position while
        // publishing the shared texture. Commit the consumer first.
        XCTAssertEqual(first.command.status, .enqueued)
        second.command.commit()
        first.command.commit()
        let mixed = second.pixel()
        XCTAssertEqual(mixed, first.pixel())
        XCTAssertEqual(Double(mixed[0]), 128, accuracy: 2)
        XCTAssertEqual(Double(mixed[2]), 128, accuracy: 2)

        request.target += request.period
        request.crossfade = 1
        let next = try draw(mixer, output, request)
        let follower = try draw(mixer, preview, request)
        XCTAssertFalse(next.shared)
        XCTAssertGreaterThan(next.serial, first.serial)
        XCTAssertTrue(follower.shared)
        XCTAssertEqual(next.serial, follower.serial)
        XCTAssertEqual(follower.pixel(), [255, 0, 0, 255])
        XCTAssertEqual(next.pixel(), follower.pixel())
    }

    func testDifferentDisplayRatesOrTargetsNeverReuseTheOtherViewsMix() throws {
        let mixer = try renderer()
        let preview = mixer.activate()
        let output = mixer.activate(isOutput: true)
        defer { [preview, output].forEach { mixer.deactivate(renderSessionID: $0) } }
        let fast = 1.0 / 60
        let slow = 1.0 / 30
        // The 30 Hz output and 60 Hz preview can periodically have exactly
        // coincident targets. Their periods still differ. Exercise both orders.
        let cases: [(Double, Double, Double)] = [
            (fast, slow, 0), (slow, fast, 0), (fast, fast, fast), (slow, slow, -fast),
            (fast, fast, 0.000_1), (0, 0, 0)
        ]
        var target = 20.0
        for (a, b, shift) in cases {
            target += 1
            let first = try draw(mixer, preview, Request(target: target, period: a))
            let second = try draw(mixer, output, Request(target: target + shift, period: b))
            XCTAssertFalse(first.shared)
            XCTAssertFalse(second.shared)
            XCTAssertNotEqual(first.serial, second.serial)
            XCTAssertEqual(second.pixel(), [0, 0, 0, 255])
        }
        let unknown = Request(target: 0)
        _ = try draw(mixer, preview, unknown)
        XCTAssertFalse(try draw(mixer, output, unknown).shared)
    }

    func testSharingRejectsChangedFramesGenerationsMixSizeAndExternalTextures() throws {
        let mixer = try renderer()
        let preview = mixer.activate()
        let output = mixer.activate(isOutput: true)
        defer { [preview, output].forEach { mixer.deactivate(renderSessionID: $0) } }
        var base = Request(a: try frame([0, 0, 255, 255]), b: try frame([255, 0, 0, 255]),
                           metadataA: tag(), metadataB: tag(load: 2))
        let other = try frame([0, 255, 0, 255])
        let changes: [(String, (inout Request) -> Void)] = [
            ("pixel buffer", { $0.a = other }),
            ("PTS", { $0.metadataB = self.tag(pts: 2, load: 2) }),
            ("load", { $0.metadataA = self.tag(load: 3) }),
            ("seek", { $0.metadataA = self.tag(seek: 1) }),
            ("loop", { $0.metadataB = self.tag(load: 2, loop: 1) }),
            ("transform", { $0.transform.isMirroredHorizontally = true }),
            ("mix", { $0.crossfade = 0 }),
            ("opacity", { $0.opacity = 0 }),
            ("size", { $0.side = 8 })
        ]
        for (name, change) in changes {
            base.target += base.period
            let producer = try draw(mixer, preview, base)
            var changed = base
            change(&changed)
            let second = try draw(mixer, output, changed)
            XCTAssertFalse(second.shared, name)
            XCTAssertGreaterThan(second.serial, producer.serial, name)
            if name == "mix" { XCTAssertEqual(second.pixel(), [0, 0, 255, 255]) }
            if name == "opacity" { XCTAssertEqual(second.pixel(), [0, 0, 0, 255]) }
        }
        let external = Request(external: try texture([0, 255, 0, 255], on: mixer.device), crossfade: 0)
        _ = try draw(mixer, preview, external)
        let again = try draw(mixer, output, external)
        XCTAssertFalse(again.shared, "A Syphon input can change in place")
        XCTAssertEqual(again.pixel(), [0, 255, 0, 255])
    }

    func testReplacingEitherRoleRetiresOnlyThatSession() throws {
        let mixer = try renderer()
        let oldPreview = mixer.activate()
        let oldOutput = mixer.activate(isOutput: true)
        let preview = mixer.activate()
        let request = Request()
        XCTAssertNil(try encode(mixer, oldPreview, request))
        mixer.deactivate(renderSessionID: oldPreview)
        _ = try draw(mixer, oldOutput, request)
        XCTAssertTrue(try draw(mixer, preview, request).shared)
        let output = mixer.activate(isOutput: true)
        XCTAssertNil(try encode(mixer, oldOutput, request))
        mixer.deactivate(renderSessionID: oldOutput)
        let fresh = try draw(mixer, preview, Request(target: 11))
        let matched = try draw(mixer, output, Request(target: 11))
        XCTAssertFalse(fresh.shared)
        XCTAssertTrue(matched.shared)
        XCTAssertEqual(matched.serial, fresh.serial)
        mixer.deactivate(renderSessionID: output)
        XCTAssertFalse(try draw(mixer, preview, Request(target: 11)).shared)
        mixer.deactivate(renderSessionID: preview)
    }
}

extension MasterOutputLifecycleTests {
    func testMissingDrawableDoesNotStrandNextPresenterOrLock() throws {
        let mixer = try renderer()
        let publisher = mixer.activate()
        let output = mixer.activate(isOutput: true)
        defer { mixer.deactivate(renderSessionID: output) }
        let red = try texture([0, 0, 255, 255], on: mixer.device)
        var tried = false
        let miss = mixer.renderBlended(
            renderSessionID: publisher, pixelBufferA: nil, pixelBufferB: nil,
            syphonTextureA: red, crossfade: 0, viewSize: CGSize(width: 2, height: 2),
            acquireDrawable: {
                tried = true
                // A view may be removed while waiting for a drawable.
                mixer.deactivate(renderSessionID: publisher)
                return nil
            })
        XCTAssertTrue(tried)
        XCTAssertNil(miss)
        let pixel = try render(mixer, session: output, a: red, b: nil, crossfade: 0)
        XCTAssertGreaterThan(pixel[2], 245)
    }
}
