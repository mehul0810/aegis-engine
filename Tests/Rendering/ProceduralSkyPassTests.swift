import AegisMetal
import Metal
import XCTest

final class ProceduralSkyPassTests: XCTestCase {
    func testSkyVariesWithWorldDirectionAndSurvivesCameraRotation() throws {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else {
            throw XCTSkip("Requires a Metal device")
        }
        let pass = try ProceduralSkyPass(device: device, colorFormat: .rgba16Float)
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float,
                                                                  width: 32, height: 32, mipmapped: false)
        descriptor.storageMode = .shared
        descriptor.usage = .renderTarget
        let texture = try XCTUnwrap(device.makeTexture(descriptor: descriptor))
        func render(forward: SIMD3<Float>, right: SIMD3<Float>, up: SIMD3<Float>, sunColor: SIMD3<Float> = .zero, halo: Float = 0) throws -> [UInt16] {
            let config = try XCTUnwrap(ProceduralSkyPass.Configuration(forward: forward, right: right, up: up,
                verticalFieldOfView: .pi / 2, aspectRatio: 1, zenith: [1, 0, 0], horizon: [0, 1, 0],
                ground: [0, 0, 1], sunDirection: [0, 0, -1], sunColor: sunColor, sunAngularRadius: 0.15,
                sunHaloStrength: halo))
            let command = try XCTUnwrap(queue.makeCommandBuffer())
            XCTAssertTrue(pass.encode(output: texture, configuration: config, command: command))
            command.commit()
            command.waitUntilCompleted()
            XCTAssertEqual(command.status, .completed)
            XCTAssertFalse(pass.encode(output: texture, configuration: config, command: command))
            var pixels = [UInt16](repeating: 0, count: 32 * 32 * 4)
            pixels.withUnsafeMutableBytes {
                texture.getBytes($0.baseAddress!, bytesPerRow: 32 * 8,
                                 from: MTLRegionMake2D(0, 0, 32, 32), mipmapLevel: 0)
            }
            return pixels
        }
        let normal = try render(forward: [0, 0, -1], right: [1, 0, 0], up: [0, 1, 0])
        let sun = try render(forward: [0, 0, -1], right: [1, 0, 0], up: [0, 1, 0], sunColor: [3, 3, 3])
        let halo = try render(forward: [0, 0, -1], right: [1, 0, 0], up: [0, 1, 0], sunColor: [3, 3, 3], halo: 1)
        let upsideDown = try render(forward: [0, 0, -1], right: [-1, 0, 0], up: [0, -1, 0])
        func component(_ data: [UInt16], _ x: Int, _ y: Int, _ c: Int) -> Float {
            Float(Float16(bitPattern: data[(y * 32 + x) * 4 + c]))
        }
        XCTAssertGreaterThan(component(sun, 16, 16, 0), component(normal, 16, 16, 0) + 2)
        XCTAssertEqual(component(halo, 16, 16, 0), component(sun, 16, 16, 0), accuracy: 0.001)
        XCTAssertGreaterThan(component(halo, 20, 16, 0), component(sun, 20, 16, 0) + 0.01)
        XCTAssertEqual(component(halo, 2, 2, 0), component(sun, 2, 2, 0), accuracy: 0.001)
        XCTAssertEqual(component(sun, 2, 2, 0), component(normal, 2, 2, 0), accuracy: 0.001)
        XCTAssertGreaterThan(component(normal, 16, 2, 0), component(normal, 16, 29, 0))
        XCTAssertGreaterThan(component(normal, 16, 29, 2), component(normal, 16, 2, 2))
        XCTAssertEqual(component(normal, 16, 2, 0), component(upsideDown, 15, 29, 0), accuracy: 0.001)
        XCTAssertNil(ProceduralSkyPass.Configuration(forward: .zero, right: [1, 0, 0], up: [0, 1, 0],
            verticalFieldOfView: 1, aspectRatio: 1, zenith: .zero, horizon: .zero, ground: .zero,
            sunDirection: [0, 0, -1], sunColor: .zero, sunAngularRadius: 0.15))
        XCTAssertNil(ProceduralSkyPass.Configuration(forward: [0, 0, -1], right: [1, 0, 0], up: [0, 1, 0],
            verticalFieldOfView: 1, aspectRatio: 1, zenith: .zero, horizon: .zero, ground: .zero,
            sunDirection: [0, 0, -1], sunColor: .zero, sunAngularRadius: 0.15, sunHaloStrength: .nan))
    }
}
