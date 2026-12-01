import AegisMetal
import Metal
import XCTest

final class HDRSpatialUpscalePassTests: XCTestCase {
    func testBudgetAndExtentAreCheckedBeforeCreatingScaler() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        XCTAssertThrowsError(try HDRSpatialUpscalePass(device: device, inputWidth: 2560, inputHeight: 1440,
            outputWidth: Int.max, outputHeight: 2160, maximumOutputBytes: .max)) { error in
            XCTAssertEqual(error as? HDRSpatialUpscalePass.Failure, .invalidExtent)
        }
        XCTAssertThrowsError(try HDRSpatialUpscalePass(device: device, inputWidth: 2560, inputHeight: 1400,
            outputWidth: 3840, outputHeight: 2160, maximumOutputBytes: .max)) { error in
            XCTAssertEqual(error as? HDRSpatialUpscalePass.Failure, .invalidExtent)
        }
        XCTAssertThrowsError(try HDRSpatialUpscalePass(device: device, inputWidth: 2560, inputHeight: 1440,
            outputWidth: 3840, outputHeight: 2160, maximumOutputBytes: 3840 * 2160 * 8 - 1)) { error in
            XCTAssertEqual(error as? HDRSpatialUpscalePass.Failure, .outputBudgetExceeded)
        }
    }

    func testSpatialPassKeepsHDRRangeAndRejectsOverlappingCommands() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        let upscale: HDRSpatialUpscalePass
        do {
            upscale = try HDRSpatialUpscalePass(device: device, inputWidth: 128, inputHeight: 72,
                outputWidth: 192, outputHeight: 108, maximumOutputBytes: 192 * 108 * 8)
        } catch HDRSpatialUpscalePass.Failure.unsupported {
            throw XCTSkip("MetalFX spatial unavailable on this device")
        }
        let info = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba16Float, width: 128, height: 72, mipmapped: false
        )
        info.storageMode = .private
        info.usage = [.renderTarget, upscale.requiredInputUsage]
        let input = try XCTUnwrap(device.makeTexture(descriptor: info))
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let pixel = try XCTUnwrap(device.makeBuffer(length: 256, options: .storageModeShared))
        for red in [2.0, 3.0] {
            let command = try XCTUnwrap(queue.makeCommandBuffer())
            let competing = try XCTUnwrap(queue.makeCommandBuffer())
            let clear = MTLRenderPassDescriptor()
            clear.colorAttachments[0].texture = input
            clear.colorAttachments[0].loadAction = .clear
            clear.colorAttachments[0].clearColor = MTLClearColorMake(red, 0.5, 0.25, 1)
            clear.colorAttachments[0].storeAction = .store
            try XCTUnwrap(command.makeRenderCommandEncoder(descriptor: clear)).endEncoding()
            let output = try XCTUnwrap(upscale.encode(source: input, command: command))
            XCTAssertNil(upscale.encode(source: input, command: competing))
            XCTAssertEqual(output.width, 192)
            XCTAssertEqual(output.height, 108)
            let readback = try XCTUnwrap(command.makeBlitCommandEncoder())
            readback.copy(from: output, sourceSlice: 0, sourceLevel: 0,
                sourceOrigin: MTLOrigin(x: 96, y: 54, z: 0), sourceSize: MTLSize(width: 1, height: 1, depth: 1),
                to: pixel, destinationOffset: 0, destinationBytesPerRow: 256, destinationBytesPerImage: 256)
            readback.endEncoding()
            command.commit()
            command.waitUntilCompleted()
            XCTAssertEqual(command.status, .completed)
            let actual = Float16(bitPattern: pixel.contents().load(as: UInt16.self))
            XCTAssertGreaterThan(actual, 1)
            XCTAssertEqual(Double(actual), red, accuracy: red * 0.025)
        }

        // A later encoder can fail after the upscale was recorded. A new pass must
        // have independent output while the abandoned command still exists.
        let abandoned = try XCTUnwrap(queue.makeCommandBuffer())
        let abandonedOutput = try XCTUnwrap(upscale.encode(source: input, command: abandoned))
        let next = try XCTUnwrap(queue.makeCommandBuffer())
        XCTAssertNil(upscale.encode(source: input, command: next))
        let replacement = try HDRSpatialUpscalePass(device: device, inputWidth: 128, inputHeight: 72,
            outputWidth: 192, outputHeight: 108, maximumOutputBytes: 192 * 108 * 8)
        let replacementOutput = try XCTUnwrap(replacement.encode(source: input, command: next))
        XCTAssertFalse(abandonedOutput === replacementOutput)
        next.commit()
        next.waitUntilCompleted()
        XCTAssertEqual(next.status, .completed)
    }
}
