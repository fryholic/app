import CoreVideo
import Metal
import QuartzCore
import XCTest

final class MediaPresentationTests: XCTestCase {
    func testVideoItemDefaultsToLocalFilenameAndAcceptsDisplayTitle() {
        let url = URL(fileURLWithPath: "/tmp/cache/media.mp4")
        XCTAssertEqual(VideoItem(url: url).title, "media.mp4")
        XCTAssertEqual(
            VideoItem(url: url, title: "Original YouTube Title 🎬").title,
            "Original YouTube Title 🎬"
        )
    }

    func testPDFUsesFillWhileOtherMediaKeepsFit() {
        XCTAssertEqual(MediaKind.pdf.contentMode, .fill)
        XCTAssertEqual(MediaKind.stillImage.contentMode, .fit)
        XCTAssertEqual(MediaKind.video.contentMode, .fit)
    }

    func testFillScaleCoversViewportWithoutDistortingSource() {
        let textureSizes = [
            SIMD2<Float>(1_920, 1_080),
            SIMD2<Float>(1_358, 1_920)
        ]
        let viewSize = SIMD2<Float>(1_920, 1_080)

        for textureSize in textureSizes {
            let scale = MetalRenderer.presentationScale(
                textureSize: textureSize,
                viewSize: viewSize,
                contentMode: .fill
            )
            let viewAspect = viewSize.x / viewSize.y

            XCTAssertGreaterThanOrEqual(scale.x, 1)
            XCTAssertGreaterThanOrEqual(scale.y, 1)
            XCTAssertEqual(
                scale.x * viewAspect / scale.y,
                textureSize.x / textureSize.y,
                accuracy: 0.0001
            )
        }
    }

    func testRotationDoesNotChangeFillSize() {
        let viewSize = CGSize(width: 1_920, height: 1_080)
        let scale = MetalRenderer.presentationScale(
            textureSize: SIMD2<Float>(1_358, 1_920),
            viewSize: SIMD2<Float>(1_920, 1_080),
            contentMode: .fill
        )
        let angles: [Float] = [0, .pi / 6, .pi / 4, .pi / 2, .pi * 3 / 4]

        for angle in angles {
            let uniforms = VideoVertexUniforms.make(
                baseScale: scale,
                viewSize: viewSize,
                flipped: false,
                transform: MediaRenderTransform(
                    rotationRadians: angle,
                    zoomScale: 1,
                    isMirroredHorizontally: false
                )
            )

            XCTAssertEqual(uniforms.transform.x, scale.x)
            XCTAssertEqual(uniforms.transform.y, scale.y)
        }
    }

    func testFillCanvasMatchesViewportAspectWithoutUpscaling() {
        let canvas = MetalRenderer.fillCanvasSize(
            textureWidth: 1_358,
            textureHeight: 1_920,
            viewSize: CGSize(width: 1_920, height: 1_080)
        )

        XCTAssertEqual(canvas.width, 1_358)
        XCTAssertEqual(canvas.height, 764)
        XCTAssertLessThanOrEqual(canvas.width, 1_358)
        XCTAssertLessThanOrEqual(canvas.height, 1_920)
        XCTAssertEqual(
            Double(canvas.width) / Double(canvas.height),
            16.0 / 9.0,
            accuracy: 0.002
        )
    }

    func testAPreviewWithoutSyphonDrawsTheSameNV12FrameAsTheSyphonPath() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("Metal is unavailable") }
        let renderer = try XCTUnwrap(MetalRenderer())
        let planes = try XCTUnwrap(renderer.texturesNV12(from: makeQuadrantNV12()))
        // A 2:1 source fits in 24 x 12 pixels, leaving four rows on either side.
        let size = CGSize(width: 24, height: 20)
        let published = try drawPreview(on: renderer.device, size: size) { drawable in
            let (buffer, texture) = try XCTUnwrap(renderer.renderYUVAndGetTexture(
                yTexture: planes.y, uvTexture: planes.uv, toDrawable: drawable, viewSize: size
            ))
            XCTAssertEqual(texture.width, 16)
            XCTAssertEqual(texture.height, 8)
            XCTAssertEqual(texture.pixelFormat, .bgra8Unorm)
            planes.resources.retainUntilCompleted(buffer)
            return buffer
        }
        let direct = try drawPreview(on: renderer.device, size: size) { drawable in
            let buffer = try XCTUnwrap(renderer.renderYUV(
                yTexture: planes.y, uvTexture: planes.uv, toDrawable: drawable, viewSize: size
            ))
            planes.resources.retainUntilCompleted(buffer)
            return buffer
        }

        // The Syphon path rounds to 8-bit BGRA between its two passes.
        XCTAssertEqual(direct.count, published.count)
        var difference = 0
        for (a, b) in zip(direct, published) {
            difference = max(difference, abs(Int(a) - Int(b)))
        }
        XCTAssertLessThanOrEqual(difference, 2)
        func green(_ x: Int, _ y: Int) -> Int { Int(direct[(y * 24 + x) * 4 + 1]) }
        XCTAssertLessThan(green(12, 3), 20)
        XCTAssertGreaterThan(green(12, 4), 30)
        XCTAssertGreaterThan(green(12, 15), 30)
        XCTAssertLessThan(green(12, 16), 20)
        XCTAssertGreaterThan(green(5, 6), green(18, 6) + 30)
        XCTAssertGreaterThan(green(18, 6), green(5, 13) + 15)
        XCTAssertGreaterThan(green(5, 13), green(18, 13) + 15)
    }

    func testPendingPreviewKeepsBothNV12MappingsAcrossCacheFlush() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("Metal is unavailable") }
        let renderer = try XCTUnwrap(MetalRenderer())
        let size = CGSize(width: 16, height: 8)
        weak var held: MetalRenderer.FrameResources?
        let pixels = try drawPreview(on: renderer.device, size: size) { drawable in
            let command = try autoreleasepool { () throws -> MTLCommandBuffer in
                let source = try makeQuadrantNV12()
                let planes = try XCTUnwrap(renderer.texturesNV12(from: source))
                XCTAssertTrue(planes.resources.pixelBuffer === source)
                XCTAssertTrue(CVMetalTextureGetTexture(planes.resources.primary) === planes.y)
                let uv = try XCTUnwrap(planes.resources.chroma)
                XCTAssertTrue(CVMetalTextureGetTexture(uv) === planes.uv)
                let buffer = try XCTUnwrap(renderer.renderYUV(
                    yTexture: planes.y, uvTexture: planes.uv, toDrawable: drawable, viewSize: size
                ))
                held = planes.resources
                planes.resources.retainUntilCompleted(buffer)
                return buffer
            }
            renderer.flushTextureCache()
            XCTAssertNotNil(held)
            return command
        }
        XCTAssertGreaterThan(pixels[1], pixels[(7 * 16 + 15) * 4 + 1])
    }

    func testStillImageRetriesAfterLosingDrawableWithoutReusingPreviousPixels() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("Metal is unavailable") }
        let renderer = try XCTUnwrap(MetalRenderer())
        let size = CGSize(width: 16, height: 8)
        func show(revision: Int, red: UInt8, loseFirstDrawable: Bool) throws -> [UInt8] {
            let id = MediaRenderSourceID(owner: ObjectIdentifier(renderer), loadID: 1, revision: revision)
            weak var held: MetalRenderer.FrameResources?
            return try drawPreview(on: renderer.device, size: size) { drawable in
                let command = try autoreleasepool { () throws -> MTLCommandBuffer in
                    let mapped = try XCTUnwrap(renderer.bgraTexture(from: makeRedBGRA(red)))
                    XCTAssertNil(mapped.resources.chroma)
                    XCTAssertTrue(CVMetalTextureGetTexture(mapped.resources.primary) === mapped.texture)
                    if loseFirstDrawable {
                        XCTAssertNil(renderer.renderStillImageAndGetTexture(
                            texture: mapped.texture, acquireDrawable: { nil }, viewSize: size,
                            transform: .identity, sourceID: id, contentMode: .fill
                        ))
                    }
                    let (buffer, _) = try XCTUnwrap(renderer.renderStillImageAndGetTexture(
                        texture: mapped.texture, acquireDrawable: { drawable }, viewSize: size,
                        transform: .identity, sourceID: id, contentMode: .fill
                    ))
                    held = mapped.resources
                    mapped.resources.retainUntilCompleted(buffer)
                    return buffer
                }
                renderer.flushTextureCache()
                XCTAssertNotNil(held)
                return command
            }
        }
        let first = try show(revision: 0, red: 32, loseFirstDrawable: false)
        let retry = try show(revision: 1, red: 224, loseFirstDrawable: true)
        XCTAssertEqual(first[2], 32)
        XCTAssertEqual(retry[2], 224)
    }

    private func makeRedBGRA(_ red: UInt8) throws -> CVPixelBuffer {
        let frame = try makeFrame(format: kCVPixelFormatType_32BGRA)
        XCTAssertEqual(CVPixelBufferLockBaseAddress(frame, []), kCVReturnSuccess)
        defer { CVPixelBufferUnlockBaseAddress(frame, []) }
        let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(frame)).assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRow(frame)
        for y in 0..<8 {
            for x in 0..<16 {
                let offset = y * stride + x * 4
                base[offset] = 0
                base[offset + 1] = 0
                base[offset + 2] = red
                base[offset + 3] = 255
            }
        }
        return frame
    }

    private func makeFrame(format: OSType) throws -> CVPixelBuffer {
        let attributes: [CFString: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
            kCVPixelBufferMetalCompatibilityKey: true
        ]
        var pixelBuffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(nil, 16, 8, format, attributes as CFDictionary, &pixelBuffer)
        XCTAssertEqual(status, kCVReturnSuccess)
        return try XCTUnwrap(pixelBuffer)
    }

    private func makeQuadrantNV12() throws -> CVPixelBuffer {
        let frame = try makeFrame(format: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange)
        XCTAssertEqual(CVPixelBufferLockBaseAddress(frame, []), kCVReturnSuccess)
        defer { CVPixelBufferUnlockBaseAddress(frame, []) }
        let yPlane = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(frame, 0)).assumingMemoryBound(to: UInt8.self)
        let uvPlane = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(frame, 1)).assumingMemoryBound(to: UInt8.self)
        let yStride = CVPixelBufferGetBytesPerRowOfPlane(frame, 0)
        let uvStride = CVPixelBufferGetBytesPerRowOfPlane(frame, 1)
        // Different brightness in each corner detects flips. Constant chroma
        // avoids differences from resampling the UV plane once versus twice.
        let luma: [UInt8] = [180, 120, 90, 64]
        for y in 0..<8 {
            for x in 0..<16 {
                yPlane[y * yStride + x] = luma[(y / 4) * 2 + x / 8]
            }
        }
        for y in 0..<4 {
            for x in 0..<8 {
                uvPlane[y * uvStride + 2 * x] = 110
                uvPlane[y * uvStride + 2 * x + 1] = 150
            }
        }
        return frame
    }

    private func drawPreview(on device: MTLDevice, size: CGSize,
                             encode: (CAMetalDrawable) throws -> MTLCommandBuffer) throws -> [UInt8] {
        let layer = CAMetalLayer()
        layer.device = device
        layer.framebufferOnly = false
        layer.pixelFormat = .bgra8Unorm
        layer.drawableSize = size
        guard let drawable = layer.nextDrawable() else { throw XCTSkip("Offscreen drawable is unavailable") }
        let buffer = try encode(drawable)
        let width = Int(size.width), height = Int(size.height)
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false
        )
        let copy = try XCTUnwrap(device.makeTexture(descriptor: descriptor))
        let blit = try XCTUnwrap(buffer.makeBlitCommandEncoder())
        blit.copy(from: drawable.texture, to: copy)
        if copy.storageMode == .managed { blit.synchronize(resource: copy) }
        blit.endEncoding()
        buffer.commit()
        buffer.waitUntilCompleted()
        XCTAssertEqual(buffer.status, .completed)
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        copy.getBytes(&bytes, bytesPerRow: width * 4, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
        return bytes
    }
}

extension MediaPresentationTests {
    func testOnlyAnIdenticalSurfaceReusesThePlaneBinding() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("Metal is unavailable") }
        let renderer = try XCTUnwrap(MetalRenderer())
        let first = try makeQuadrantNV12()
        let second = try makeQuadrantNV12()
        let a = try XCTUnwrap(renderer.texturesNV12(from: first))
        let b = try XCTUnwrap(renderer.texturesNV12(from: first))
        XCTAssertTrue(a.resources === b.resources)
        let c = try XCTUnwrap(renderer.texturesNV12(from: second))
        XCTAssertFalse(a.resources === c.resources)
        renderer.releaseMapping()
        let d = try XCTUnwrap(renderer.texturesNV12(from: second))
        XCTAssertFalse(c.resources === d.resources)
    }
}
