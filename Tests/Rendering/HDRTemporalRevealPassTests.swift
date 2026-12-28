import AegisMetal
import Metal
import XCTest

final class HDRTemporalRevealPassTests: XCTestCase {
    func testBudgetAndDimensions() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        XCTAssertThrowsError(try HDRTemporalUpscalePass(device: device, inputWidth: 640, inputHeight: 360,
            outputWidth: 1280, outputHeight: 720, revealMode: .localCorrection2x, maximumTextureBytes: 640*360*74-1)) {
            XCTAssertEqual($0 as? HDRTemporalUpscalePass.Failure, .budget)
        }
        XCTAssertThrowsError(try HDRTemporalUpscalePass(device: device, inputWidth: 640, inputHeight: 360,
            outputWidth: 960, outputHeight: 540, revealMode: .localCorrection2x, maximumTextureBytes: .max)) {
            XCTAssertEqual($0 as? HDRTemporalUpscalePass.Failure, .invalidExtent)
        }
        for invalid in [Int.min, 0, 2049, Int.max] {
            XCTAssertThrowsError(try HDRTemporalRevealPass(device: device, inputWidth: invalid,
                                                          inputHeight: 1, maximumTextureBytes: .max)) {
                XCTAssertEqual($0 as? HDRTemporalRevealPass.Failure, .invalidExtent)
            }
        }
        XCTAssertThrowsError(try HDRTemporalRevealPass(device: device, inputWidth: 640, inputHeight: 360,
                                                      maximumTextureBytes: 640*360*33-1)) {
            XCTAssertEqual($0 as? HDRTemporalRevealPass.Failure, .budget)
        }
    }

    func testMotionJitterResetAndFailedAdmission() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        let queue = try XCTUnwrap(device.makeCommandQueue())
        var pass = try HDRTemporalRevealPass(device: device, inputWidth: 8, inputHeight: 4, maximumTextureBytes: 1056)
        XCTAssertEqual(pass.logicalTextureBytes, 1056)
        func texture(_ format: MTLPixelFormat, scale: Int = 1) throws -> any MTLTexture {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: 8*scale,
                                                            height: 4*scale, mipmapped: false)
            d.storageMode = .shared
            d.usage = .shaderRead
            return try XCTUnwrap(device.makeTexture(descriptor: d))
        }
        func fill<T>(_ texture: any MTLTexture, _ pixels: [T]) {
            pixels.withUnsafeBytes {
                texture.replace(region: MTLRegionMake2D(0, 0, texture.width, texture.height),
                                mipmapLevel: 0, withBytes: $0.baseAddress!,
                                bytesPerRow: texture.width * MemoryLayout<T>.stride)
            }
        }
        let input = try texture(.rgba16Float), raw = try texture(.rgba16Float, scale: 2)
        let mask = try texture(.r8Unorm), motion = try texture(.rg16Float)
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .depth32Float, width: 8, height: 4, mipmapped: false)
        d.storageMode = .private
        d.usage = [.renderTarget, .shaderRead]
        let depth = try XCTUnwrap(device.makeTexture(descriptor: d))
        let rawColor = SIMD4<Float16>(10, 12, 14, 0.5)
        fill(raw, Array(repeating: rawColor, count: 128))
        fill(input, (0..<32).map { SIMD4<Float16>(Float16($0 % 8), 2, 1, 1) })
        let buffer = try XCTUnwrap(device.makeBuffer(length: 256, options: .storageModeShared))
        var lastOutput: (any MTLTexture)?
        func draw(_ column: Int?, shift: Float = 0, shiftY: Float = 0, velocity: Float = 0,
                  cut: Bool = false, z: Double = 0.25, thin: Bool = false,
                  splitDepth: Bool = false, rightDepth: Float = 0.875, rightMotion: Float? = nil,
                  lowerDepth: Float? = nil, row: Int = 0, skyRamp: Bool = false) throws -> [SIMD4<Float16>] {
            var flags = [UInt8](repeating: 0, count: 32)
            if let column {
                for i in flags.indices where i % 8 == column || (!thin && i % 8 == column - 1) {
                    flags[i] = 255
                }
            }
            fill(mask, flags)
            fill(motion, (0..<32).map { i in
                SIMD2<Float16>(Float16(i % 8 < 3 ? velocity : (rightMotion ?? velocity)), 0)
            })
            let command = try XCTUnwrap(queue.makeCommandBuffer())
            let clear = MTLRenderPassDescriptor()
            clear.depthAttachment.texture = depth
            clear.depthAttachment.loadAction = .clear
            clear.depthAttachment.storeAction = .store
            clear.depthAttachment.clearDepth = z
            try XCTUnwrap(command.makeRenderCommandEncoder(descriptor: clear)).endEncoding()
            if splitDepth {
                let staging = try XCTUnwrap(device.makeBuffer(length: 4 * 256, options: .storageModeShared))
                let values = staging.contents().bindMemory(to: Float.self, capacity: 256)
                for y in 0..<4 {
                    for x in 0..<8 {
                        let rowDepth: Float = x < 3 ? 0.25 : rightDepth
                        // At (2,1) the positive diagonal alone reaches sky.
                        values[y * 64 + x] = skyRamp ? min(1, 0.375 + Float(x+y)*0.125)
                            : (y == 0 ? rowDepth : (lowerDepth ?? rowDepth))
                    }
                }
                let upload = try XCTUnwrap(command.makeBlitCommandEncoder())
                upload.copy(from: staging, sourceOffset: 0, sourceBytesPerRow: 256, sourceBytesPerImage: 1024,
                            sourceSize: MTLSize(width: 8, height: 4, depth: 1), to: depth,
                            destinationSlice: 0, destinationLevel: 0, destinationOrigin: .init())
                upload.endEncoding()
            }
            let result = try XCTUnwrap(pass.encode(source: input, reconstructed: raw, motion: motion,
                reactive: mask, depth: depth, jitter: [shift, shiftY], reset: cut, command: command))
            lastOutput = result
            let blit = try XCTUnwrap(command.makeBlitCommandEncoder())
            blit.copy(from: result, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: 0, y: row, z: 0),
                      sourceSize: MTLSize(width: 16, height: 1, depth: 1), to: buffer,
                      destinationOffset: 0, destinationBytesPerRow: 256, destinationBytesPerImage: 256)
            blit.endEncoding()
            command.commit()
            command.waitUntilCompleted()
            guard command.status == .completed else { XCTFail("Metal command failed"); throw HDRTemporalRevealPass.Failure.allocation }
            return Array(UnsafeBufferPointer(start: buffer.contents().assumingMemoryBound(to: SIMD4<Float16>.self), count: 16))
        }
        let unchanged = Array(repeating: rawColor, count: 16)
        XCTAssertEqual(try draw(3), unchanged)
        XCTAssertEqual(try draw(2, thin: true), unchanged)
        let exposed = try draw(2, shift: -0.25)
        XCTAssertEqual(exposed[5], [2, 2, 1, 0.5])
        XCTAssertEqual(exposed[4], [1.5, 2, 1, 0.5])
        XCTAssertEqual(exposed[7], rawColor)
        let next = try draw(nil, shift: 0.25, velocity: -1)
        XCTAssertEqual(next[7], [6.75, 7, 7.5, 0.5])
        XCTAssertEqual(next[3], rawColor)
        XCTAssertEqual(try draw(nil), unchanged)
        XCTAssertEqual(try draw(2)[5].x, 2.25)
        // The actor and the wall can both be reactive. A depth jump
        // must start fresh even at exactly the previous screen position.
        XCTAssertEqual(try draw(2, z: 0.9)[5].x, 2.25)
        XCTAssertEqual(try draw(2, z: 0.9)[5].x, 8.0625)
        XCTAssertEqual(try draw(4, cut: true), unchanged)
        XCTAssertEqual(try draw(nil), unchanged)
        let command = try XCTUnwrap(queue.makeCommandBuffer())
        let alias = try XCTUnwrap(lastOutput?.makeTextureView(pixelFormat: .rgba16Float))
        XCTAssertNil(pass.encode(source: input, reconstructed: alias, motion: motion, reactive: mask, depth: depth,
                                 jitter: .zero, reset: false, command: command))
        XCTAssertEqual(try draw(2), unchanged)
        XCTAssertEqual(try draw(2)[5].x, 2.25)
        XCTAssertNil(pass.encode(source: input, reconstructed: input, motion: motion, reactive: mask, depth: depth,
                                 jitter: .zero, reset: false, command: command))
        XCTAssertEqual(try draw(2), unchanged)
        XCTAssertEqual(try draw(2)[5].x, 2.25)
        XCTAssertNil(pass.encode(source: input, reconstructed: raw, motion: motion, reactive: mask, depth: depth,
                                 jitter: [.nan, 0], reset: false, command: command))
        XCTAssertEqual(try draw(2), unchanged)
        // A nonlinear row distinguishes filtering compensation from a
        // blanket high-pass. At the center of column 2 no x blend occurred.
        let row: [Float16] = [0, 0, 2, 3, 3, 3, 3, 3]
        fill(input, (0..<32).map { SIMD4<Float16>(row[$0 % 8], 2, 1, 1) })
        let aligned = try draw(2, shift: -0.25, shiftY: 0.25)
        XCTAssertEqual(aligned[5], [2, 2, 1, 0.5])
        // Halfway between columns 1 and 2 the unsharpened value is 1.
        // Its immediate horizontal samples are 0 and 2.5.
        XCTAssertEqual(aligned[4].x, 0.984375)
        XCTAssertEqual(try draw(nil, cut: true), unchanged)
        // Quarter-texel offset gives 2.25 plus 75% of a 1/32 correction.
        XCTAssertEqual(try draw(2, shiftY: 0.25)[5].x, 2.2734375)

        // At the same aligned sample, a depth boundary between columns 2 and 3
        // calls for the box integral of the piecewise linear row. Its two
        // half intervals have means 1.75 and 2.125, giving 1.9375.
        XCTAssertEqual(try draw(2, cut: true, splitDepth: true), unchanged)
        XCTAssertEqual(try draw(nil, splitDepth: true), unchanged)
        XCTAssertEqual(try draw(2, thin: true, splitDepth: true), unchanged)
        let edge = try draw(2, shift: -0.25, shiftY: 0.25, splitDepth: true)
        // The scaler predicts more red, opposing the integral. Preserve
        // the point sample instead of pulling it toward a darker layer.
        XCTAssertEqual(edge[5], [2, 2, 1, 0.5])
        XCTAssertEqual(edge[6], rawColor)
        XCTAssertEqual(edge[7], rawColor)
        XCTAssertEqual(try draw(nil, cut: true), unchanged)
        XCTAssertEqual(try draw(2, splitDepth: true)[6], rawColor)
        XCTAssertEqual(try draw(3, shift: 0.25, splitDepth: true)[5], [2.5, 2, 1, 0.5])
        // When the scaler agrees, clamp to the integral or retain its
        // fractional projection. Other channels cannot leak into the result.
        for (red, expected): (Float16, Float16) in [(1, 1.9375), (1.96875, 1.96875)] {
            fill(raw, Array(repeating: SIMD4<Float16>(red, 12, 14, 0.5), count: 128))
            let supported = try draw(2, shift: -0.25, shiftY: 0.25, splitDepth: true)
            XCTAssertEqual(supported[5], [expected, 2, 1, 0.5])
        }

        // A shallow step is inside one depth bin. Only the box touches
        // the step at the center. Halfway across it, point variance is
        // maximal and the scaler contribution clamps to the tap range.
        fill(raw, Array(repeating: SIMD4<Float16>(1.5, 12, 14, 0.5), count: 128))
        let shallow = try draw(3, shift: -0.25, splitDepth: true, rightDepth: 0.27)
        XCTAssertEqual(shallow[5], [1.75, 2, 1, 0.5])
        XCTAssertEqual(shallow[6], [2, 2, 1, 0.5])
        let separating = try draw(3, shift: -0.25, splitDepth: true, rightDepth: 0.27, rightMotion: 5)
        XCTAssertEqual(separating[5], [2, 2, 1, 0.5])
        XCTAssertEqual(separating[6], [2.5, 2, 1, 0.5])
        let fastEdge = try draw(3, shift: -0.25, splitDepth: true, rightMotion: 5)
        XCTAssertEqual(fastEdge[5], [2, 2, 1, 0.5])

        // Unclamped samples distinguish variance weighting from a fixed
        // mix. At 3.5 px of motion spread, smoothstep retains 27/32.
        fill(raw, Array(repeating: SIMD4<Float16>(2.25, 12, 14, 0.5), count: 128))
        let half = try draw(3, shift: -0.25, splitDepth: true, rightDepth: 0.27)
        XCTAssertEqual(half[6].x, 2.25)
        let partial = try draw(3, shift: -0.25, splitDepth: true, rightDepth: 0.27, rightMotion: 3.5)
        XCTAssertEqual(partial[6].x, 2.2890625)
        let quarter = try draw(3, splitDepth: true, rightDepth: 0.27)
        XCTAssertEqual(quarter[6].x, 2.3125)

        // At the top row center only the box reaches the third layer.
        // The point still crosses the shallow step, with full variance.
        let junction = try draw(3, shift: -0.25, shiftY: 0.25, splitDepth: true,
                                rightDepth: 0.27, lowerDepth: 0.875)
        XCTAssertEqual(junction[6], [2.25, 2, 1, 0.5])
        let drifting = try draw(3, shift: -0.25, velocity: -0.5, splitDepth: true, rightDepth: 0.27)
        XCTAssertEqual(drifting[6].x, 2.28125)

        // Two input pixels of relative travel attenuate a deep edge
        // before the existing 3...5 pixel fade begins.
        fill(raw, Array(repeating: SIMD4<Float16>(1.5, 12, 14, 0.5), count: 128))
        let movingEdge = try draw(3, shift: -0.25, shiftY: 0.25, splitDepth: true, rightMotion: 2)
        XCTAssertEqual(movingEdge[5].x, Float16(2.0 - 0.0625 / sqrt(1.5)))

        // After two rejections, half-pixel motion at a half step must
        // remove stale history, while a center retains the original blend.
        _ = try draw(nil, cut: true)
        _ = try draw(3, shift: 0.25, shiftY: 0.25, velocity: -0.5)
        let repeated = try draw(3, shift: 0.25, shiftY: 0.25, velocity: -0.5)
        XCTAssertEqual(repeated[5], [2.5, 2, 1, 0.5])
        XCTAssertEqual(repeated[6].x, 1.875)

        // An unmasked plane with stale dark history needs a lighting-only
        // correction. The default pass must continue to preserve that history.
        fill(raw, Array(repeating: rawColor, count: 128))
        let bright = SIMD4<Float16>(20, 24, 28, 1)
        fill(input, Array(repeating: bright, count: 32))
        XCTAssertEqual(try draw(nil, cut: true, row: 3), unchanged)
        XCTAssertEqual(try draw(nil, row: 3), unchanged)
        pass = try HDRTemporalRevealPass(device: device, inputWidth: 8, inputHeight: 4,
                                        maximumTextureBytes: 1056, planarLighting: true)
        XCTAssertEqual(pass.logicalTextureBytes, 1056)
        XCTAssertEqual(try draw(nil, row: 3), unchanged)
        let lit = try draw(nil, row: 3)
        XCTAssertEqual(lit[5].x, bright.x, accuracy: 0.0625)
        XCTAssertEqual(lit[5].w, rawColor.w)
        XCTAssertEqual(lit[0], rawColor)
        XCTAssertEqual(try draw(nil, splitDepth: true, row: 3)[5], rawColor)
        XCTAssertEqual(try draw(nil, splitDepth: true, row: 3, skyRamp: true)[5], rawColor)
        XCTAssertEqual(try draw(nil, z: 1, row: 3), unchanged)
        XCTAssertEqual(try draw(nil, cut: true, row: 3), unchanged)
        fill(input, Array(repeating: rawColor, count: 32))
        XCTAssertEqual(try draw(nil, row: 3), unchanged)
    }
}
