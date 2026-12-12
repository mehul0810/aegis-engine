import AegisMetal
import Metal
import MetalFX
import XCTest

final class Metal4HDRSpatialUpscalePassTests: XCTestCase {
    func testExtentAndBudgetAreValidatedBeforeMetal4Creation() throws {
        guard #available(macOS 26.0, *) else { throw XCTSkip("Metal 4 requires macOS 26") }
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        XCTAssertThrowsError(try Metal4HDRSpatialUpscalePass(device: device, inputWidth: 2560, inputHeight: 1400,
            outputWidth: 3840, outputHeight: 2160, maximumOutputBytes: .max)) { error in
            XCTAssertEqual(error as? Metal4HDRSpatialUpscalePass.Failure, .invalidExtent)
        }
        XCTAssertThrowsError(try Metal4HDRSpatialUpscalePass(device: device, inputWidth: 2560, inputHeight: 1440,
            outputWidth: 3840, outputHeight: 2160, maximumOutputBytes: 3840 * 2160 * 8 - 1)) { error in
            XCTAssertEqual(error as? Metal4HDRSpatialUpscalePass.Failure, .outputBudgetExceeded)
        }
    }

    func testMetal4MetalFXSpatialOutputPreservesUniformHDRInput() throws {
        guard #available(macOS 26.0, *) else { throw XCTSkip("Metal 4 requires macOS 26") }
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        guard MTLFXSpatialScalerDescriptor.supportsMetal4FX(device) else {
            throw XCTSkip("Metal 4 MetalFX spatial scaling unavailable on this device")
        }
        let pass: Metal4HDRSpatialUpscalePass
        do {
            pass = try Metal4HDRSpatialUpscalePass(device: device, inputWidth: 64, inputHeight: 36,
                outputWidth: 128, outputHeight: 72, maximumOutputBytes: 128 * 72 * 8)
        } catch Metal4HDRSpatialUpscalePass.Failure.unsupported {
            throw XCTSkip("Metal 4 compiler or scaler unavailable")
        }

        let sourceDescriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float,
            width: 64, height: 36, mipmapped: false)
        sourceDescriptor.storageMode = .shared
        sourceDescriptor.usage = [.shaderRead, pass.requiredInputUsage]
        let source = try XCTUnwrap(device.makeTexture(descriptor: sourceDescriptor))
        var pixels = Array(repeating: Float16(0), count: 64 * 36 * 4)
        for pixel in 0..<(64 * 36) {
            pixels[pixel * 4] = 2
            pixels[pixel * 4 + 1] = 1.5
            pixels[pixel * 4 + 2] = 0.5
            pixels[pixel * 4 + 3] = 1
        }
        pixels.withUnsafeBytes { bytes in
            source.replace(region: MTLRegionMake2D(0, 0, 64, 36), mipmapLevel: 0,
                           withBytes: bytes.baseAddress!, bytesPerRow: 64 * 4 * MemoryLayout<Float16>.size)
        }

        let outputDescriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float,
            width: 128, height: 72, mipmapped: false)
        outputDescriptor.storageMode = .private
        outputDescriptor.usage = [.shaderRead, pass.requiredOutputUsage]
        let output = try XCTUnwrap(device.makeTexture(descriptor: outputDescriptor))

        let residencyDescriptor = MTLResidencySetDescriptor()
        residencyDescriptor.initialCapacity = 2
        let residency = try device.makeResidencySet(descriptor: residencyDescriptor)
        residency.addAllocation(source)
        residency.addAllocation(output)
        residency.commit()

        let queue = try XCTUnwrap(device.makeMTL4CommandQueue())
        let allocator = try XCTUnwrap(device.makeCommandAllocator())
        let commandBuffer = try XCTUnwrap(device.makeCommandBuffer())
        commandBuffer.beginCommandBuffer(allocator: allocator)
        commandBuffer.useResidencySet(residency)
        XCTAssertTrue(pass.encode(source: source, output: output, commandBuffer: commandBuffer))
        commandBuffer.endCommandBuffer()

        let event = try XCTUnwrap(device.makeSharedEvent())
        queue.commit([commandBuffer])
        queue.signalEvent(event, value: 1)
        XCTAssertTrue(event.wait(untilSignaledValue: 1, timeoutMS: 3_000), "Metal 4 upscale did not complete")

        let readbackQueue = try XCTUnwrap(device.makeCommandQueue())
        let readback = try XCTUnwrap(readbackQueue.makeCommandBuffer())
        let buffer = try XCTUnwrap(device.makeBuffer(length: 256, options: .storageModeShared))
        let blit = try XCTUnwrap(readback.makeBlitCommandEncoder())
        blit.copy(from: output, sourceSlice: 0, sourceLevel: 0,
                  sourceOrigin: MTLOrigin(x: 64, y: 36, z: 0), sourceSize: MTLSize(width: 1, height: 1, depth: 1),
                  to: buffer, destinationOffset: 0, destinationBytesPerRow: 256, destinationBytesPerImage: 256)
        blit.endEncoding()
        readback.commit()
        readback.waitUntilCompleted()
        XCTAssertEqual(readback.status, .completed)
        let components = buffer.contents().bindMemory(to: UInt16.self, capacity: 4)
        XCTAssertEqual(Double(Float16(bitPattern: components[0])), 2, accuracy: 0.025)
        XCTAssertEqual(Double(Float16(bitPattern: components[1])), 1.5, accuracy: 0.025)
        XCTAssertEqual(Double(Float16(bitPattern: components[2])), 0.5, accuracy: 0.025)
        XCTAssertEqual(Float16(bitPattern: components[3]), 1)
    }
}
