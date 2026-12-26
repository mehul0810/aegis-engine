import AegisMetal
import Metal
import XCTest

final class CinematicFocusPassTests: XCTestCase {
    func testBoundedFocusAdmissionAndFlatField() throws {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue()
        else { throw XCTSkip("Metal unavailable") }
        let pass = try CinematicFocusPass(device: device)
        let focus = try XCTUnwrap(CinematicCameraOptics.Focus(focalLengthMM: 100, fNumber: 1,
            sensorWidthMM: 24, focusDistanceMetres: 1, maximumRadiusPixels: 8, rings: 1))
        let optics = try XCTUnwrap(CinematicCameraOptics(focus: focus,
            absoluteDepthToleranceMetres: 0.01, relativeDepthTolerance: 0.01))
        func texture(_ format: MTLPixelFormat, width: Int = 32) throws -> any MTLTexture {
            let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: width, height: 32, mipmapped: false)
            desc.storageMode = .shared; desc.usage = [.shaderRead, .shaderWrite]
            return try XCTUnwrap(device.makeTexture(descriptor: desc))
        }
        let source = try texture(.rgba16Float), depth = try texture(.r32Float), output = try texture(.rgba16Float)
        let invalid = try texture(.rgba16Float, width: 16)
        let color = Array(repeating: SIMD4<Float16>(2, 0.5, 0.25, 1), count: 1024)
        let distances = Array(repeating: Float(3), count: 1024)
        color.withUnsafeBytes { source.replace(region: MTLRegionMake2D(0,0,32,32), mipmapLevel: 0,
                                             withBytes: $0.baseAddress!, bytesPerRow: 32*8) }
        distances.withUnsafeBytes { depth.replace(region: MTLRegionMake2D(0,0,32,32), mipmapLevel: 0,
                                                 withBytes: $0.baseAddress!, bytesPerRow: 32*4) }
        let command = try XCTUnwrap(queue.makeCommandBuffer())
        XCTAssertFalse(pass.encode(source: source, linearDepth: depth, output: source, optics: optics,
            maximumOutputBytes: .max, maximumSampleCount: 9*1024, command: command))
        XCTAssertFalse(pass.encode(source: source, linearDepth: depth, output: invalid, optics: optics,
            maximumOutputBytes: .max, maximumSampleCount: 9*1024, command: command))
        XCTAssertFalse(pass.encode(source: source, linearDepth: depth, output: output, optics: optics,
            maximumOutputBytes: output.allocatedSize, maximumSampleCount: 9*1024-1, command: command))
        XCTAssertTrue(pass.encode(source: source, linearDepth: depth, output: output, optics: optics,
            maximumOutputBytes: output.allocatedSize, maximumSampleCount: 9*1024, command: command))
        command.commit(); command.waitUntilCompleted()
        XCTAssertEqual(command.status, .completed)
        var read = SIMD4<Float16>.zero
        withUnsafeMutableBytes(of: &read) { output.getBytes($0.baseAddress!, bytesPerRow: 8,
            from: MTLRegionMake2D(16,16,1,1), mipmapLevel: 0) }
        XCTAssertEqual(read, color[0])
    }
}
