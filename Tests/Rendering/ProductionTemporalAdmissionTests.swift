import AegisMetal
import Metal
import MetalFX
import XCTest

final class ProductionTemporalAdmissionTests: XCTestCase {
    func testMalformedProductionTemporalInputsAndBudgetAreRejected() throws {
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue(),
              MTLFXTemporalScalerDescriptor.supportsDevice(device) else { throw XCTSkip("MetalFX unavailable") }
        XCTAssertThrowsError(try ProductionTemporalUpscalePass(device: device, inputWidth: 16,
            inputHeight: 16, maximumTextureBytes: 1))
        let pass = try ProductionTemporalUpscalePass(device: device, inputWidth: 16, inputHeight: 16)
        XCTAssertEqual(pass.logicalTextureBytes, 20_480)
        func texture(_ format: MTLPixelFormat, _ extent: Int) throws -> any MTLTexture {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format,
                width: extent, height: extent, mipmapped: false)
            d.usage = [.shaderRead, .renderTarget]
            d.storageMode = .private
            return try XCTUnwrap(device.makeTexture(descriptor: d))
        }
        let source = try texture(.rgba16Float, 16), depth = try texture(.depth32Float, 16)
        let motion = try texture(.rg16Float, 16), output = try texture(.bgra8Unorm_srgb, 32)
        let command = try XCTUnwrap(queue.makeCommandBuffer())
        XCTAssertFalse(pass.encode(colorHDR: source, depthTexture: depth, velocityTexture: motion,
            output: output, jitter: [.nan, 0], command: command))
        XCTAssertFalse(pass.encode(colorHDR: source, depthTexture: source, velocityTexture: motion,
            output: output, command: command))
        XCTAssertFalse(pass.encode(colorHDR: source, depthTexture: depth, velocityTexture: motion,
            output: source, command: command))
        XCTAssertTrue(pass.lastReset)
    }
}
