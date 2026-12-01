import AegisMetal
import Foundation
import Metal
import XCTest

final class CubeArrayTextureTests: XCTestCase {
    func testRejectsDimensionsAndLengthsBeforeTextureCreation() throws {
        guard let queue = MTLCreateSystemDefaultDevice()?.makeCommandQueue() else { throw XCTSkip("Metal unavailable") }
        for (side, cubes) in [(0, 1), (-1, 1), (257, 1), (1, 0), (1, 17), (Int.max, Int.max)] {
            XCTAssertThrowsError(try CubeArrayTexture.make(queue: queue, side: side, cubes: cubes,
                                                            rgba: Data(), encoding: .linear)) {
                XCTAssertEqual($0 as? CubeArrayTexture.Failure, .invalidDimensions)
            }
        }
        for count in [0, 23, 25] {
            XCTAssertThrowsError(try CubeArrayTexture.make(queue: queue, side: 1, cubes: 1,
                                                            rgba: Data(repeating: 1, count: count), encoding: .linear)) {
                XCTAssertEqual($0 as? CubeArrayTexture.Failure, .invalidLength)
            }
        }
        let single = try CubeArrayTexture.make(queue: queue, side: 1, cubes: 1,
                                              rgba: Data(repeating: 42, count: 24), encoding: .linear)
        XCTAssertEqual(single.logicalBytes, 24)
        XCTAssertEqual(single.texture.mipmapLevelCount, 1)
    }

    func testTwoCubesPreserveFaceOrderAndSampleBothMipLevels() throws {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue()
        else { throw XCTSkip("Metal unavailable") }
        let source = """
        #include <metal_stdlib>
        using namespace metal;
        kernel void sampleCubes(texturecube_array<float> cubes [[texture(0)]],
                                device float4 *out [[buffer(0)]], uint i [[thread_position_in_grid]]) {
            constexpr float3 direction[] = { float3(1,0,0), float3(-1,0,0), float3(0,1,0),
                                            float3(0,-1,0), float3(0,0,1), float3(0,0,-1) };
            constexpr sampler s(filter::nearest, mip_filter::nearest);
            out[i] = cubes.sample(s, direction[i % 6], (i / 6) % 2, level(float(i / 12) * 2));
        }
        """
        let library = try device.makeLibrary(source: source, options: nil)
        let function = try XCTUnwrap(library.makeFunction(name: "sampleCubes"))
        let pipeline = try device.makeComputePipelineState(function: function)
        let side = 4
        var bytes = [UInt8]()
        for slice in 0..<12 {
            for _ in 0..<(side * side) {
                bytes += [UInt8(16 + 17 * slice), UInt8(250 - 11 * slice), UInt8(23 + 9 * slice), 255]
            }
        }
        for encoding: CubeArrayTexture.Encoding in [.linear, .sRGB] {
            let upload = try CubeArrayTexture.make(queue: queue, side: side, cubes: 2,
                                                   rgba: Data(bytes), encoding: encoding)
            let texture = upload.texture
            XCTAssertEqual(texture.textureType, .typeCubeArray)
            XCTAssertEqual(texture.arrayLength, 2)
            XCTAssertEqual(texture.mipmapLevelCount, 3)
            XCTAssertEqual(upload.logicalBytes, 12 * (16 + 4 + 1) * 4)
            XCTAssertEqual(texture.pixelFormat, encoding == .sRGB ? .rgba8Unorm_srgb : .rgba8Unorm)
            for slice in 0..<12 {
                var pixel = [UInt8](repeating: 0, count: 4)
                texture.getBytes(&pixel, bytesPerRow: 4, bytesPerImage: 4, from: MTLRegionMake2D(0, 0, 1, 1),
                                 mipmapLevel: 2, slice: slice)
                XCTAssertEqual(pixel, Array(bytes[(slice * side * side * 4)..<(slice * side * side * 4 + 4)]))
            }
            let output = try XCTUnwrap(device.makeBuffer(length: 24 * MemoryLayout<SIMD4<Float>>.stride,
                                                          options: .storageModeShared))
            let command = try XCTUnwrap(queue.makeCommandBuffer())
            let encoder = try XCTUnwrap(command.makeComputeCommandEncoder())
            encoder.setComputePipelineState(pipeline)
            encoder.setTexture(texture, index: 0)
            encoder.setBuffer(output, offset: 0, index: 0)
            encoder.dispatchThreads(MTLSize(width: 24, height: 1, depth: 1),
                                    threadsPerThreadgroup: MTLSize(width: 24, height: 1, depth: 1))
            encoder.endEncoding()
            command.commit()
            command.waitUntilCompleted()
            XCTAssertEqual(command.status, .completed)
            let values = output.contents().bindMemory(to: SIMD4<Float>.self, capacity: 24)
            for i in 0..<24 {
                let slice = i % 12
                for channel in 0..<4 {
                    let value = Float(bytes[slice * side * side * 4 + channel]) / 255
                    let expected: Float
                    if encoding == .sRGB && channel < 3 {
                        expected = value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
                    } else { expected = value }
                    XCTAssertEqual(values[i][channel], expected, accuracy: 0.002, "slice \(slice), sample \(i)")
                }
            }
        }
    }

    func testMipsRespectColorEncodingAndIncludeOddEdges() throws {
        guard let queue = MTLCreateSystemDefaultDevice()?.makeCommandQueue() else { throw XCTSkip("Metal unavailable") }
        // Half black and half white. Mip averaging should occur in linear light
        // for sRGB, with alpha retained as a linear channel.
        let texels: [UInt8] = [0, 0, 0, 0, 255, 255, 255, 255,
                               0, 0, 0, 0, 255, 255, 255, 255]
        let data = Data(Array(repeating: texels, count: 6).flatMap { $0 })
        for encoding: CubeArrayTexture.Encoding in [.linear, .sRGB] {
            let texture = try CubeArrayTexture.make(queue: queue, side: 2, cubes: 1,
                                                   rgba: data, encoding: encoding).texture
            var result = [UInt8](repeating: 0, count: 4)
            texture.getBytes(&result, bytesPerRow: 4, bytesPerImage: 4, from: MTLRegionMake2D(0, 0, 1, 1),
                             mipmapLevel: 1, slice: 0)
            let expected = encoding == .sRGB ? 188 : 128
            for c in 0..<3 { XCTAssertEqual(Int(result[c]), expected, accuracy: 2) }
            XCTAssertEqual(Int(result[3]), 128, accuracy: 1)
        }
        // Include a distinctive final row and column in a non-power-of-two face.
        var odd = [UInt8](repeating: 0, count: 6 * 3 * 3 * 4)
        for slice in 0..<6 {
            for y in 0..<3 { for x in 0..<3 {
                let i = (slice * 9 + y * 3 + x) * 4
                odd[i] = x == 2 || y == 2 ? 255 : 0
                odd[i + 3] = 255
            }}
        }
        for encoding: CubeArrayTexture.Encoding in [.linear, .sRGB] {
            let upload = try CubeArrayTexture.make(queue: queue, side: 3, cubes: 1, rgba: Data(odd), encoding: encoding)
            XCTAssertEqual(upload.logicalBytes, 6 * (9 + 1) * 4)
            var pixel = [UInt8](repeating: 0, count: 4)
            upload.texture.getBytes(&pixel, bytesPerRow: 4, bytesPerImage: 4, from: MTLRegionMake2D(0, 0, 1, 1),
                                    mipmapLevel: 1, slice: 0)
            XCTAssertEqual(Int(pixel[0]), encoding == .sRGB ? 197 : 142, accuracy: 1)
        }
    }

    func testConsumerSizedUploadAccountsForAllMips() throws {
        guard let queue = MTLCreateSystemDefaultDevice()?.makeCommandQueue() else { throw XCTSkip("Metal unavailable") }
        let source = Data(repeating: 91, count: 2 * 6 * 256 * 256 * 4)
        let upload = try CubeArrayTexture.make(queue: queue, side: 256, cubes: 2, rgba: source, encoding: .sRGB)
        XCTAssertEqual(upload.texture.arrayLength, 2)
        XCTAssertEqual(upload.texture.mipmapLevelCount, 9)
        XCTAssertEqual(upload.logicalBytes, 12 * 87381 * 4)
        var pixel = [UInt8](repeating: 0, count: 4)
        upload.texture.getBytes(&pixel, bytesPerRow: 4, bytesPerImage: 4, from: MTLRegionMake2D(0, 0, 1, 1),
                                mipmapLevel: 8, slice: 11)
        XCTAssertEqual(pixel, [91, 91, 91, 91])
    }

    func testOffAxisFaceOrientationThroughLastCube() throws {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue()
        else { throw XCTSkip("Metal unavailable") }
        let source = """
        #include <metal_stdlib>
        using namespace metal;
        kernel void probe(texturecube_array<float> cubes [[texture(0)]],
                          device float4 *out [[buffer(0)]], uint i [[thread_position_in_grid]]) {
            uint cube = i / 24, face = (i / 4) % 6, ray = i % 4;
            float s = ray == 0 ? 0. : (ray == 2 ? 2./3. : -2./3.);
            float t = ray == 0 ? 0. : (ray == 3 ? 2./3. : -2./3.);
            float3 direction;
            switch (face) {
            case 0: direction = float3( 1, -t, -s); break;
            case 1: direction = float3(-1, -t,  s); break;
            case 2: direction = float3( s,  1,  t); break;
            case 3: direction = float3( s, -1, -t); break;
            case 4: direction = float3( s, -t,  1); break;
            default: direction = float3(-s, -t, -1); break;
            }
            constexpr sampler nearest(filter::nearest, mip_filter::nearest);
            out[i] = cubes.sample(nearest, direction, cube, level(0.));
        }
        """
        let library = try device.makeLibrary(source: source, options: nil)
        let pipeline = try device.makeComputePipelineState(function: XCTUnwrap(library.makeFunction(name: "probe")))
        let side = 3, cubeCount = CubeArrayTexture.maximumCubes
        var bytes = [UInt8]()
        for cube in 0..<cubeCount {
            for face in 0..<6 {
                for y in 0..<side {
                    for x in 0..<side {
                        bytes += [UInt8(7 + cube * 15), UInt8(13 + face * 35), UInt8(5 + y * 50 + x * 20), 255]
                    }
                }
            }
        }
        let texture = try CubeArrayTexture.make(queue: queue, side: side, cubes: cubeCount,
                                                rgba: Data(bytes), encoding: .linear).texture
        let sampleCount = cubeCount * 24
        let output = try XCTUnwrap(device.makeBuffer(length: sampleCount * MemoryLayout<SIMD4<Float>>.stride,
                                                      options: .storageModeShared))
        let command = try XCTUnwrap(queue.makeCommandBuffer())
        let encoder = try XCTUnwrap(command.makeComputeCommandEncoder())
        encoder.setComputePipelineState(pipeline)
        encoder.setTexture(texture, index: 0)
        encoder.setBuffer(output, offset: 0, index: 0)
        encoder.dispatchThreads(MTLSize(width: sampleCount, height: 1, depth: 1),
                                threadsPerThreadgroup: MTLSize(width: pipeline.threadExecutionWidth, height: 1, depth: 1))
        encoder.endEncoding()
        command.commit()
        command.waitUntilCompleted()
        XCTAssertEqual(command.status, .completed)
        let values = output.contents().bindMemory(to: SIMD4<Float>.self, capacity: sampleCount)
        for i in 0..<sampleCount {
            let cube = i / 24, face = (i / 4) % 6, ray = i % 4
            let x = ray == 0 ? 1 : (ray == 2 ? 2 : 0)
            let y = ray == 0 ? 1 : (ray == 3 ? 2 : 0)
            let expected = SIMD4<Float>(Float(7 + cube * 15), Float(13 + face * 35),
                                        Float(5 + y * 50 + x * 20), 255) / 255
            for channel in 0..<4 {
                XCTAssertEqual(values[i][channel], expected[channel], accuracy: 0.001,
                               "cube \(cube), face \(face), ray \(ray), channel \(channel)")
            }
        }
    }
}
