import AegisMetal
import Metal
import MetalFX
import XCTest
import simd

final class HDRTemporalUpscalePassTests: XCTestCase {
    func testBudgetAndAspectBeforeDeviceSupport() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        XCTAssertThrowsError(try HDRTemporalUpscalePass(device: device, inputWidth: Int.max, inputHeight: 360,
            outputWidth: 1280, outputHeight: 720, maximumTextureBytes: .max)) {
            XCTAssertEqual($0 as? HDRTemporalUpscalePass.Failure, .invalidExtent)
        }
        XCTAssertThrowsError(try HDRTemporalUpscalePass(device: device, inputWidth: 640, inputHeight: 361,
            outputWidth: 1280, outputHeight: 720, maximumTextureBytes: .max)) {
            XCTAssertEqual($0 as? HDRTemporalUpscalePass.Failure, .invalidExtent)
        }
        XCTAssertThrowsError(try HDRTemporalUpscalePass(device: device, inputWidth: 640, inputHeight: 360,
            outputWidth: 1280, outputHeight: 720, maximumTextureBytes: 1280 * 720 * 8 + 640 * 360 * 4 - 1)) {
            XCTAssertEqual($0 as? HDRTemporalUpscalePass.Failure, .budget)
        }
    }

    func testCameraMotionExcludesJitterAndResetsAfterInvalidFrame() throws {
        guard let device = MTLCreateSystemDefaultDevice(),
              MTLFXTemporalScalerDescriptor.supportsDevice(device) else { throw XCTSkip("Temporal unavailable") }
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let pass = try HDRTemporalUpscalePass(device: device, inputWidth: 640, inputHeight: 360,
            outputWidth: 1280, outputHeight: 720, maximumTextureBytes: 9 << 20)
        func texture(_ format: MTLPixelFormat, _ usage: MTLTextureUsage) throws -> any MTLTexture {
            let info = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: 640, height: 360,
                                                                mipmapped: false)
            info.storageMode = .private
            info.usage = [.renderTarget, usage]
            return try XCTUnwrap(device.makeTexture(descriptor: info))
        }
        let color = try texture(.rgba16Float, pass.requiredInputUsage)
        let depth = try texture(.depth32Float, pass.requiredDepthUsage)
        let pixels = try XCTUnwrap(device.makeBuffer(length: 512, options: .storageModeShared))
        for frame in 0..<4 {
            let command = try XCTUnwrap(queue.makeCommandBuffer())
            let desc = MTLRenderPassDescriptor()
            desc.colorAttachments[0].texture = color
            desc.colorAttachments[0].loadAction = .clear
            desc.colorAttachments[0].clearColor = MTLClearColorMake(2, 0.5, 0.25, 1)
            desc.colorAttachments[0].storeAction = .store
            desc.depthAttachment.texture = depth
            desc.depthAttachment.loadAction = .clear
            desc.depthAttachment.clearDepth = 0.5
            desc.depthAttachment.storeAction = .store
            try XCTUnwrap(command.makeRenderCommandEncoder(descriptor: desc)).endEncoding()
            var vp = matrix_identity_float4x4
            vp.columns.3.x = Float(frame) * (2 / 320)
            vp.columns.3.y = Float(frame) * (1 / 180)
            if frame == 2 {
                XCTAssertNil(pass.encode(source: color, depth: depth, viewProjection: vp,
                                         reset: false, jitter: [.nan, 0], command: command))
            }
            let jitter: SIMD2<Float> = frame.isMultiple(of: 2) ? [0.25, -0.25] : [-0.25, 0.25]
            let output = try XCTUnwrap(pass.encode(source: color, depth: depth, viewProjection: vp,
                                                  reset: frame == 3, jitter: jitter, command: command))
            XCTAssertEqual(pass.lastReset, frame != 1)
            let blit = try XCTUnwrap(command.makeBlitCommandEncoder())
            for (index, texture) in [pass.motion, output].enumerated() {
                blit.copy(from: texture, sourceSlice: 0, sourceLevel: 0,
                          sourceOrigin: MTLOrigin(x: texture.width / 2, y: texture.height / 2, z: 0),
                          sourceSize: MTLSize(width: 1, height: 1, depth: 1), to: pixels,
                          destinationOffset: index * 256, destinationBytesPerRow: 256, destinationBytesPerImage: 256)
            }
            blit.endEncoding()
            command.commit()
            command.waitUntilCompleted()
            XCTAssertEqual(command.status, .completed)
            func read(_ offset: Int) -> Float {
                Float(Float16(bitPattern: pixels.contents().load(fromByteOffset: offset, as: UInt16.self)))
            }
            XCTAssertEqual(read(0), frame == 1 ? -2 : 0, accuracy: 0.01)
            XCTAssertEqual(read(2), frame == 1 ? 1 : 0, accuracy: 0.01)
            XCTAssertGreaterThan(read(256), 1)
        }
    }
}
