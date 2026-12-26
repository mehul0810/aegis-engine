import Metal
import XCTest
@testable import AegisMetal

final class CinematicGradeInputTests: XCTestCase {
    func testBloomRejectsAliasedAndMalformedScratchBeforeEncoding() throws {
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue() else { throw XCTSkip("Metal unavailable") }
        let pass = try HDRBloomPass(device: device)
        func texture(_ w: Int, _ h: Int, _ usage: MTLTextureUsage = [.shaderRead, .shaderWrite]) throws -> any MTLTexture {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float,
                width: w, height: h, mipmapped: false)
            descriptor.usage = usage
            descriptor.storageMode = .private
            return try XCTUnwrap(device.makeTexture(descriptor: descriptor))
        }
        let command = try XCTUnwrap(queue.makeCommandBuffer())
        let source = try texture(65, 33), scratch = try texture(32, 16)
        let output = try texture(65, 33), other = try texture(32, 16)
        XCTAssertFalse(pass.encode(sceneHDR: source, scratchHalfA: scratch,
            scratchHalfB: scratch, outputHDR: output, command: command))
        XCTAssertFalse(pass.encode(sceneHDR: source, scratchHalfA: scratch,
            scratchHalfB: other, outputHDR: source, command: command))
        let wrong = try texture(33, 17)
        XCTAssertFalse(pass.encode(sceneHDR: source, scratchHalfA: wrong,
            scratchHalfB: wrong, outputHDR: output, command: command))
        let readOnly = try texture(32, 16, [.shaderRead])
        XCTAssertFalse(pass.encode(sceneHDR: source, scratchHalfA: readOnly,
            scratchHalfB: other, outputHDR: output, command: command))
        XCTAssertTrue(pass.encode(sceneHDR: source, scratchHalfA: scratch,
            scratchHalfB: other, outputHDR: output, command: command))
        XCTAssertNil(HDRBloomPass.Settings(threshold: .greatestFiniteMagnitude, knee: 1, intensity: 1, compositeStrength: 1))
    }

    func testGradeRejectsNonCubicTableAliasedOutputAndExtendedHDR() throws {
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue() else { throw XCTSkip("Metal unavailable") }
        func image(_ format: MTLPixelFormat) throws -> any MTLTexture {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: 4, height: 4, mipmapped: false)
            d.usage = [.shaderRead, .renderTarget]
            return try XCTUnwrap(device.makeTexture(descriptor: d))
        }
        func table(_ height: Int) throws -> any MTLTexture {
            let d = MTLTextureDescriptor()
            d.textureType = .type3D; d.pixelFormat = .rgba8Unorm
            d.width = 2; d.height = height; d.depth = 2; d.usage = [.shaderRead]
            return try XCTUnwrap(device.makeTexture(descriptor: d))
        }
        let command = try XCTUnwrap(queue.makeCommandBuffer())
        let source = try image(.rgba8Unorm), output = try image(.rgba8Unorm)
        let valid = try table(2), invalid = try table(3)
        XCTAssertFalse(try ToneMapPass.encodeLUT3D(device: device, source: source, lut: invalid,
            output: output, command: command))
        XCTAssertFalse(try ToneMapPass.encodeLUT3D(device: device, source: source, lut: valid,
            output: source, command: command))
        let hdr = try image(.rgba16Float), hdrOutput = try image(.rgba16Float)
        XCTAssertFalse(try ToneMapPass.encodeLUT3D(device: device, source: hdr, lut: valid,
            output: hdrOutput, command: command))
        XCTAssertFalse(try ToneMapPass.encodeLUT3D(device: device, source: source, lut: valid,
            output: output, blend: 1.1, command: command))
    }
}
