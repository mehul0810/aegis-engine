import AegisMetal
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
        guard let device = MTLCreateSystemDefaultDevice(), device.hasUnifiedMemory, device.supportsBCTextureCompression else {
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
                    out[image.get_width() * (image.get_width()*i + p.y) + p.x] = image.sample(s, (float2(p)+0.5f)/float(image.get_width()), level(i*0.5f));
            }
            """, options: nil)
        let pipeline = try device.makeComputePipelineState(function: XCTUnwrap(library.makeFunction(name: "probe")))
        let output = try XCTUnwrap(device.makeBuffer(length: 64 * 64 * 3 * MemoryLayout<SIMD4<Float>>.stride,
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
            let map: BlockTextureUpload.Map = normals ? .normalXY : .colorSRGB
            let texture = BlockTextureUpload.make(device: device, map: map, width: 8, height: 8,
                levels: 2, rgba: compressed ? rgba : bytes, blocks: compressed ? bytes : nil, maximumUploadBytes: 320)
            if compressed, let texture {
                XCTAssertEqual(texture.pixelFormat, normals ? .bc5_rgUnorm : .bc1_rgba_srgb)
            }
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
                encoder.dispatchThreadgroups(.init(width: texture.width / 8, height: texture.height / 8, depth: 1),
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
            return Array(UnsafeBufferPointer(start: output.contents().assumingMemoryBound(to: SIMD4<Float>.self), count: texture.width * texture.height * 3))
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
        rgba = linear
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

        // 64² and 32² authored paving. Sample every texel at LOD 0 and
        // the matching LOD 0.5 and 1 coordinates. Keep the endpoint controls
        // above stricter than the RGB565 quantization bound below.
        for map in [BlockTextureUpload.Map.colorSRGB, .normalXY, .scalar] {
            let (source, cooked) = paving(map)
            func make(_ payload: [UInt8]?, budget: Int, width: Int = 64,
                      levels: Int = 2) -> (any MTLTexture)? {
                BlockTextureUpload.make(device: device, map: map, width: width, height: 64,
                    levels: levels, rgba: source, blocks: payload, maximumUploadBytes: budget)
            }
            func timed(_ payload: [UInt8]?) throws -> any MTLTexture {
                let bytes = payload?.count ?? source.count
                let start = DispatchTime.now().uptimeNanoseconds
                let texture = try XCTUnwrap(make(payload, budget: bytes))
                let ns = DispatchTime.now().uptimeNanoseconds - start
                print("Paving \(map) bytes \(bytes) allocation and upload ns \(ns)")
                return texture
            }
            let baseline = try timed(nil)
            let original = try measure(baseline)
            XCTAssertNil(make(cooked, budget: cooked.count - 1))
            XCTAssertNil(make(cooked, budget: source.count, width: .max))
            XCTAssertNil(make(cooked, budget: source.count, levels: 6))
            XCTAssertNil(make(Array(cooked.dropLast()), budget: source.count))
            XCTAssertNil(make(cooked + [0], budget: source.count))
            XCTAssertEqual(try measure(baseline), original)
            let texture = try timed(cooked)
            XCTAssertNotEqual(texture.pixelFormat, baseline.pixelFormat)
            let compressed = try measure(texture)
            var error: Float = 0
            for (before, after) in zip(original, compressed) {
                let difference: Float
                switch map {
                case .colorSRGB: difference = simd_reduce_max(simd_abs(before - after))
                case .normalXY:
                    let chord = simd_distance(normal(before), normal(after))
                    difference = 2 * asin(min(1, chord / 2)) * 180 / .pi
                case .scalar: difference = abs(before.x - after.x)
                default: difference = simd_reduce_max(simd_abs(before - after))
                }
                XCTAssertTrue(difference.isFinite)
                error = max(error, difference)
            }
            print("Paving \(map) maximum error \(error)")
            let tolerance: Float = map == .normalXY ? 0.25 : (map == .scalar ? 1.0 / 255 : 0.04)
            XCTAssertLessThanOrEqual(error, tolerance)
        }
    }

    /// Two authored tones per block. Encode the joint selector independently
    /// from the reference raster. Little-endian BC1, BC4 and BC5 endpoints.
    private func paving(_ map: BlockTextureUpload.Map) -> ([UInt8], [UInt8]) {
        func rgb565(_ p: SIMD4<UInt8>) -> [UInt8] {
            let r = (Int(p.x) * 31 + 127) / 255
            let g = (Int(p.y) * 63 + 127) / 255
            let b = (Int(p.z) * 31 + 127) / 255
            let word = (r << 11) | (g << 5) | b
            return [UInt8(truncatingIfNeeded: word), UInt8(word >> 8)]
        }
        var source = [UInt8](), cooked = [UInt8]()
        for side in [64, 32] {
            var raster = [UInt8](repeating: 255, count: side * side * 4)
            for by in stride(from: 0, to: side, by: 4) {
                for bx in stride(from: 0, to: side, by: 4) {
                    let grain = UInt8((bx * 13 + by * 17) % 33)
                    let stone: SIMD4<UInt8>, joint: SIMD4<UInt8>
                    switch map {
                    case .colorSRGB:
                        stone = [142 + grain, 90 + grain, 55 + grain, 255]
                        joint = [75, 69, 64, 255]
                    case .normalXY:
                        stone = [120 + grain, 112 + grain, 0, 255]
                        joint = [92, 163, 0, 255]
                    case .scalar:
                        stone = [135 + grain, 0, 0, 255]
                        joint = [222, 0, 0, 255]
                    default:
                        stone = [142 + grain, 90 + grain, 55 + grain, 255]
                        joint = [75, 69, 64, 255]
                    }
                    var colorBits: UInt32 = 0, channelBits: UInt64 = 0
                    for i in 0..<16 {
                        let x = bx + i % 4, y = by + i / 4
                        let mortar = y % (side / 8) == 0 || (x + (y / (side / 8)) * (side / 8)) % (side / 4) == 0
                        let pixel = mortar ? joint : stone
                        for c in 0..<4 { raster[(y * side + x) * 4 + c] = pixel[c] }
                        if mortar {
                            colorBits |= 1 << (2 * i)
                            channelBits |= 1 << (3 * i)
                        }
                    }
                    if map == .colorSRGB {
                        cooked += rgb565(stone) + rgb565(joint)
                        for n in 0..<4 { cooked.append(UInt8(truncatingIfNeeded: colorBits >> (8 * n))) }
                    } else {
                        for c in 0..<(map == .normalXY ? 2 : 1) {
                            cooked += [stone[c], joint[c]]
                            for n in 0..<6 { cooked.append(UInt8(truncatingIfNeeded: channelBits >> (8 * n))) }
                        }
                    }
                }
            }
            source += raster
        }
        return (source, cooked)
    }
}
