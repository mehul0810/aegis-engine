import AegisMetal
import Metal
import MetalFX
import XCTest

final class SerialMetal4SpatialPassTests: XCTestCase {
    func testSerialHDRRejectionReuseAndCrossQueueReadback() throws {
        guard #available(macOS 26.0, *), let device = MTLCreateSystemDefaultDevice(),
              device.supportsFamily(.metal4), MTLFXSpatialScalerDescriptor.supportsMetal4FX(device)
        else { throw XCTSkip("Metal 4 MetalFX unavailable") }

        let pass: SerialMetal4SpatialPass
        do {
            pass = try SerialMetal4SpatialPass(device: device, inputWidth: 64, inputHeight: 36,
                outputWidth: 128, outputHeight: 72, maximumOutputBytes: 128 * 72 * 8)
        } catch Metal4SpatialUpscalePass.Failure.unsupported {
            throw XCTSkip("Metal 4 compiler or scaler unavailable")
        }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float,
            width: 64, height: 36, mipmapped: false)
        descriptor.storageMode = .shared
        descriptor.usage = [.shaderRead, pass.requiredInputUsage]
        let source = try XCTUnwrap(device.makeTexture(descriptor: descriptor))
        descriptor.width = 63
        let wrong = try XCTUnwrap(device.makeTexture(descriptor: descriptor))
        func resolve(_ value: Float16) throws -> any MTLTexture {
            let data = Array(repeating: SIMD4<Float16>(value, 0.5, 0.25, 1), count: 64 * 36)
            data.withUnsafeBytes {
                source.replace(region: MTLRegionMake2D(0, 0, 64, 36), mipmapLevel: 0,
                               withBytes: $0.baseAddress!, bytesPerRow: 64 * 8)
            }
            return try pass.resolve(source: source)
        }
        let first = try resolve(2)
        XCTAssertThrowsError(try pass.resolve(source: wrong)) {
            XCTAssertEqual($0 as? SerialMetal4SpatialPass.Failure, .invalidInput)
        }
        XCTAssertNil(pass.lastGPUTimeMS)
        let second = try resolve(0.75)
        XCTAssertFalse(first === second)
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let command = try XCTUnwrap(queue.makeCommandBuffer())
        let blit = try XCTUnwrap(command.makeBlitCommandEncoder())
        let pixels = try XCTUnwrap(device.makeBuffer(length: 512, options: .storageModeShared))
        for (index, texture) in [first, second].enumerated() {
            blit.copy(from: texture, sourceSlice: 0, sourceLevel: 0,
                      sourceOrigin: MTLOrigin(x: 64, y: 36, z: 0), sourceSize: MTLSize(width: 1, height: 1, depth: 1),
                      to: pixels, destinationOffset: index * 256, destinationBytesPerRow: 256, destinationBytesPerImage: 256)
        }
        blit.endEncoding()
        let done = DispatchSemaphore(value: 0)
        command.addCompletedHandler { _ in done.signal() }
        command.commit()
        guard done.wait(timeout: .now() + .seconds(3)) == .success else { return XCTFail("Readback timed out") }
        XCTAssertEqual(command.status, .completed)
        let memory = pixels.contents()
        XCTAssertEqual(Double(memory.load(as: Float16.self)), 2, accuracy: 0.025)
        XCTAssertEqual(Double(memory.load(fromByteOffset: 256, as: Float16.self)), 0.75, accuracy: 0.025)
    }
}
