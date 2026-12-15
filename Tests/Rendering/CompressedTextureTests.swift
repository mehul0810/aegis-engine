import Metal
import simd
import XCTest

final class CompressedTextureTests: XCTestCase {
    // Frozen control: 8x8 and 4x4, 40 BC1 bytes vs 320 RGBA bytes, one
    // trilinear midpoint, <= 1/255 error, 1 MiB per texture, GPU p95 < 33.34 ms.
    func testBC1ColorAndMipTransitionAgainstRGBA() throws {
        guard ProcessInfo.processInfo.environment["AEGIS_TEST_BC1"] == "1" else {
            throw XCTSkip("Set AEGIS_TEST_BC1=1 for the optional BC1 sampling control")
        }
        guard let device = MTLCreateSystemDefaultDevice(), device.supportsBCTextureCompression else {
            throw XCTSkip("Requires a Metal device with BC texture compression")
        }
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let library = try device.makeLibrary(source: """
            #include <metal_stdlib>
            using namespace metal;
            kernel void probe(texture2d<float> image [[texture(0)]],
                              device float4 *out [[buffer(0)]], uint2 p [[thread_position_in_grid]]) {
                constexpr sampler s(coord::normalized, filter::nearest, mip_filter::linear);
                for (uint i = 0; i < 3; ++i)
                    out[64*i + p.y*8 + p.x] = image.sample(s, (float2(p)+0.5f)/8.0f, level(i*0.5f));
            }
            """, options: nil)
        let pipeline = try device.makeComputePipelineState(function: XCTUnwrap(library.makeFunction(name: "probe")))
        let output = try XCTUnwrap(device.makeBuffer(length: 192 * MemoryLayout<SIMD4<Float>>.stride,
                                                    options: .storageModeShared))
        // Little-endian RGB565 red/green endpoints. Alternate endpoint
        // selectors across each row. At LOD 1 the texture becomes blue.
        let tile: [UInt8] = [0, 248, 224, 7, 0x44, 0x11, 0x44, 0x11]
        let blocks: [UInt8] = Array(repeating: tile, count: 4).flatMap { $0 } + [31, 0, 0, 0, 0, 0, 0, 0]
        var rgba = [UInt8]()
        for y in 0..<8 {
            for x in 0..<8 {
                rgba += (x+y).isMultiple(of: 2) ? [255, 0, 0, 255] : [0, 255, 0, 255]
            }
        }
        for _ in 0..<16 { rgba += [0, 0, 255, 255] }

        func upload(_ bytes: [UInt8], compressed: Bool, normals: Bool = false) -> (any MTLTexture)? {
            let blockBytes = normals ? 16 : 8
            let format: MTLPixelFormat = normals ? (compressed ? .bc5_rgUnorm : .rgba8Unorm)
                                                 : (compressed ? .bc1_rgba_srgb : .rgba8Unorm_srgb)
            guard bytes.count == (compressed ? blockBytes * 5 : 320) else { return nil }
            let start = DispatchTime.now().uptimeNanoseconds
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: format, width: 8, height: 8, mipmapped: true)
            descriptor.mipmapLevelCount = 2
            descriptor.storageMode = .shared
            descriptor.usage = .shaderRead
            guard let texture = device.makeTexture(descriptor: descriptor) else { return nil }
            bytes.withUnsafeBytes { raw in
                texture.replace(region: MTLRegionMake2D(0, 0, 8, 8), mipmapLevel: 0,
                                withBytes: raw.baseAddress!, bytesPerRow: compressed ? 2 * blockBytes : 32)
                texture.replace(region: MTLRegionMake2D(0, 0, 4, 4), mipmapLevel: 1,
                                withBytes: raw.baseAddress!.advanced(by: compressed ? 4 * blockBytes : 256),
                                bytesPerRow: compressed ? blockBytes : 16)
            }
            let ns = DispatchTime.now().uptimeNanoseconds - start
            print("Texture payload bytes \(bytes.count) allocation and upload ns \(ns)")
            return texture
        }

        func measure(_ texture: any MTLTexture) throws -> [SIMD4<Float>] {
            XCTAssertLessThanOrEqual(texture.allocatedSize, 1 << 20)
            memset(output.contents(), 0, output.length)
            var times = [Double]()
            for _ in 0..<20 {
                let command = try XCTUnwrap(queue.makeCommandBuffer())
                let encoder = try XCTUnwrap(command.makeComputeCommandEncoder())
                encoder.setComputePipelineState(pipeline)
                encoder.setTexture(texture, index: 0)
                encoder.setBuffer(output, offset: 0, index: 0)
                encoder.dispatchThreadgroups(.init(width: 1, height: 1, depth: 1),
                                             threadsPerThreadgroup: .init(width: 8, height: 8, depth: 1))
                encoder.endEncoding()
                command.commit()
                command.waitUntilCompleted()
                XCTAssertEqual(command.status, .completed)
                times.append((command.gpuEndTime - command.gpuStartTime) * 1000)
            }
            let p95 = times.sorted()[18]
            XCTAssertGreaterThan(p95, 0)
            XCTAssertLessThan(p95, 33.34)
            print("Texture format \(texture.pixelFormat.rawValue) allocated bytes \(texture.allocatedSize) GPU p95 ms \(p95)")
            return Array(UnsafeBufferPointer(start: output.contents().assumingMemoryBound(to: SIMD4<Float>.self), count: 192))
        }

        let fallback = try XCTUnwrap(upload(rgba, compressed: false))
        XCTAssertNil(upload(Array(blocks.dropLast()), compressed: true))
        XCTAssertNil(upload(blocks + [0], compressed: true))
        let reference = try measure(fallback)
        XCTAssertEqual(reference[0], SIMD4<Float>(1, 0, 0, 1))
        XCTAssertEqual(reference[1], SIMD4<Float>(0, 1, 0, 1))
        XCTAssertEqual(reference[128], SIMD4<Float>(0, 0, 1, 1))
        XCTAssertEqual(reference[64].z, 0.5, accuracy: 1.0 / 255)
        let candidate = try measure(XCTUnwrap(upload(blocks, compressed: true)))
        for (a, b) in zip(reference, candidate) {
            for channel in 0..<4 { XCTAssertEqual(a[channel], b[channel], accuracy: 1.0 / 255) }
        }

        // BC5 uses two endpoint blocks. Sample a bent normal transitioning
        // to the opposite slope. Reconstruct Z after filtering in linear RG.
        func block(_ x: UInt8, _ y: UInt8) -> [UInt8] {
            [x, 0, 0, 0, 0, 0, 0, 0, y, 0, 0, 0, 0, 0, 0, 0]
        }
        let bc5 = Array(repeating: block(192, 96), count: 4).flatMap { $0 } + block(64, 160)
        let linear = Array<[UInt8]>(repeating: [192, 96, 0, 255], count: 64).flatMap { $0 }
            + Array<[UInt8]>(repeating: [64, 160, 0, 255], count: 16).flatMap { $0 }
        XCTAssertNil(upload(Array(bc5.dropLast()), compressed: true, normals: true))
        let ref = try measure(XCTUnwrap(upload(linear, compressed: false, normals: true)))
        let packed = try measure(XCTUnwrap(upload(bc5, compressed: true, normals: true)))
        XCTAssertGreaterThan(ref[0].x, 0.7)
        XCTAssertLessThan(ref[128].x, 0.3)
        XCTAssertEqual(ref[64].x, 128.0 / 255, accuracy: 1.0 / 255)
        func normal(_ sample: SIMD4<Float>) -> SIMD3<Float> {
            let xy = SIMD2(sample.x, sample.y) * 2 - 1
            return SIMD3(xy, sqrt(max(0, 1 - simd_length_squared(xy))))
        }
        var worst: Float = 0
        for (a, b) in zip(ref, packed) {
            let chord = simd_distance(normal(a), normal(b))
            XCTAssertTrue(chord.isFinite)
            worst = max(worst, 2 * asin(min(1, chord / 2)) * 180 / .pi)
        }
        XCTAssertLessThanOrEqual(worst, 0.25)
        print("BC5 maximum normal error degrees \(worst)")
    }
}
