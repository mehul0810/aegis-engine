import AegisMetal
import Foundation
import Metal
import simd

extension RoomRoute {
    /// A cool outdoor and warm sheltered probe. The centre four texels
    /// are brighter so the mip oracle must average in linear space.
    func probes() async throws {
        let queue = host.renderer.queue
        let source = """
        #include <metal_stdlib>
        using namespace metal;
        kernel void roomProbes(texturecube_array<float> cubes [[texture(0)]],
            device float4 *colors [[buffer(0)]], uint i [[thread_position_in_grid]]) {
            constexpr float3 axis[] = {float3(1,0,0),float3(-1,0,0),float3(0,1,0),
                                       float3(0,-1,0),float3(0,0,1),float3(0,0,-1)};
            constexpr sampler s(filter::nearest, mip_filter::nearest);
            colors[i] = cubes.sample(s, axis[i%6], (i/6)%2, level(float(i/12)));
        }
        """
        let library = try await queue.device.makeLibrary(source: source, options: nil)
        guard let kernel = library.makeFunction(name: "roomProbes") else { throw RenderError.resources }
        let pipeline = try await queue.device.makeComputePipelineState(function: kernel)
        var bytes = Data()
        var expected: [SIMD3<Float>] = []
        func linear(_ byte: UInt8) -> Float {
            let value = Float(byte) / 255
            return pow((value + 0.055) / 1.055, 2.4)
        }
        for i in 0..<12 {
            let red: UInt8 = i < 6 ? 60 : 202, green = UInt8(72 + 12 * i), blue: UInt8 = i < 6 ? 212 : 55
            expected.append([linear(red), linear(green), linear(blue)])
            for pixel in 0..<16 {
                let bright = [5, 6, 9, 10].contains(pixel)
                bytes.append(contentsOf: [red, green, bright ? blue : 32, 255])
            }
        }
        func sample(_ upload: CubeArrayTexture.Upload) throws -> [SIMD3<Float>] {
            guard upload.texture.mipmapLevelCount == 3, upload.logicalBytes == 1008,
                  let buffer = queue.device.makeBuffer(length: 36 * 16, options: .storageModeShared),
                  let command = queue.makeCommandBuffer(), let encoder = command.makeComputeCommandEncoder()
            else { throw RenderError.resources }
            encoder.setComputePipelineState(pipeline)
            encoder.setTexture(upload.texture, index: 0)
            encoder.setBuffer(buffer, offset: 0, index: 0)
            encoder.dispatchThreads(.init(width: 36, height: 1, depth: 1),
                                    threadsPerThreadgroup: .init(width: 12, height: 1, depth: 1))
            encoder.endEncoding()
            command.commit()
            command.waitUntilCompleted()
            guard command.status == .completed else { throw RenderError.resources }
            let pixels = buffer.contents().assumingMemoryBound(to: SIMD4<Float>.self)
            var samples: [SIMD3<Float>] = []
            for i in 0..<36 {
                let rgb = SIMD3<Float>(pixels[i].x, pixels[i].y, pixels[i].z)
                var reference = expected[i % 12]
                if i >= 12 { reference.z = (reference.z + 3 * linear(32)) / 4 }
                guard simd_distance(rgb, reference) <= 0.01 else { throw RenderError.badCommand("Cube sample \(i)") }
                samples.append(rgb)
            }
            return samples
        }
        var active = try CubeArrayTexture.make(queue: queue, side: 4, cubes: 2, rgba: bytes, encoding: .sRGB)
        let colors = try sample(active)
        let day = try await draw(scene(distance: 1, tint: colors[2]), display: true)
        let shade = try await draw(scene(distance: 1, tint: colors[8]), display: true)
        do {
            active = try CubeArrayTexture.make(queue: queue, side: 4, cubes: 2, rgba: bytes.dropLast(), encoding: .sRGB)
            throw RenderError.resources
        } catch CubeArrayTexture.Failure.invalidLength { }
        let retained = try sample(active)
        guard colors == retained, day != shade, try await draw(scene(distance: 1, tint: retained[8])) == shade
        else { throw RenderError.badCommand("Probe replacement") }
        print("Two room probes, 36 linear samples, invalid replacement rejected")
    }
}
