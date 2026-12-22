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
        let pass = try HDRTemporalRevealPass(device: device, inputWidth: 8, inputHeight: 4, maximumTextureBytes: 1056)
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
                  cut: Bool = false, z: Double = 0.25, thin: Bool = false) throws -> [SIMD4<Float16>] {
            var flags = [UInt8](repeating: 0, count: 32)
            if let column {
                for i in flags.indices where i % 8 == column || (!thin && i % 8 == column - 1) {
                    flags[i] = 255
                }
            }
            fill(mask, flags)
            fill(motion, Array(repeating: SIMD2<Float16>(Float16(velocity), 0), count: 32))
            let command = try XCTUnwrap(queue.makeCommandBuffer())
            let clear = MTLRenderPassDescriptor()
            clear.depthAttachment.texture = depth
            clear.depthAttachment.loadAction = .clear
            clear.depthAttachment.storeAction = .store
            clear.depthAttachment.clearDepth = z
            try XCTUnwrap(command.makeRenderCommandEncoder(descriptor: clear)).endEncoding()
            let result = try XCTUnwrap(pass.encode(source: input, reconstructed: raw, motion: motion,
                reactive: mask, depth: depth, jitter: [shift, shiftY], reset: cut, command: command))
            lastOutput = result
            let blit = try XCTUnwrap(command.makeBlitCommandEncoder())
            blit.copy(from: result, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(),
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
    }
}
