import AegisMetal
import Foundation
import Metal

extension RoomRoute {
    /// Relight a 32 x 32 crop of the sample's room in linear light.
    func lookup() async throws {
        let queue = host.renderer.queue
        let device = queue.device
        let source = """
        #include <metal_stdlib>
        using namespace metal;
        kernel void gain(texture2d<half, access::write> lut [[texture(0)]],
                         constant float4 &g [[buffer(0)]], uint2 p [[thread_position_in_grid]]) {
            lut.write(half4(g + float4(float2(p) * 0.25, 0, 0)), p);
        }
        vertex float4 triangle(uint i [[vertex_id]]) {
            return float4(i == 1 ? 3 : -1, i == 2 ? 3 : -1, 0, 1);
        }
        fragment float4 illuminate(float4 pos [[position]], texture2d<float> room [[texture(0)]],
                                   texture2d<float> lut [[texture(1)]]) {
            uint2 p = uint2(pos.xy);
            return room.read(p) * lut.read(p / 16);
        }
        """
        let library = try await device.makeLibrary(source: source, options: nil)
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = library.makeFunction(name: "triangle")
        descriptor.fragmentFunction = library.makeFunction(name: "illuminate")
        descriptor.colorAttachments[0].pixelFormat = .rgba16Float
        let pipeline = try await device.makeRenderPipelineState(descriptor: descriptor)
        let input = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm_srgb,
            width: 32, height: 32, mipmapped: false)
        input.storageMode = .shared
        input.usage = .shaderRead
        let output = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float,
            width: 32, height: 32, mipmapped: false)
        output.storageMode = .shared
        output.usage = .renderTarget
        guard let kernel = library.makeFunction(name: "gain"), let room = device.makeTexture(descriptor: input),
              let target = device.makeTexture(descriptor: output) else { throw RenderError.resources }
        let pass = try HDRLightingLookupPass(queue: queue, kernel: kernel, width: 2, height: 2, maximumTextureBytes: 32)
        let frame = try await draw(scene(distance: 1))
        let offset = (164 * 640 + 304) * 4
        let region = MTLRegionMake2D(0, 0, 32, 32)
        frame.withUnsafeBytes {
            room.replace(region: region, mipmapLevel: 0, withBytes: $0.baseAddress! + offset, bytesPerRow: 640 * 4)
        }
        var retained: (any MTLTexture)?
        func render(_ gain: Float, deny: Bool = false) throws -> [Float16] {
            guard let command = queue.makeCommandBuffer() else { throw RenderError.resources }
            let updated = pass.encode(parameters: [deny ? .nan : gain, 0.75, 1.25, 1], command: command)
            if let updated { retained = updated }
            guard (updated == nil) == deny, let table = retained else { throw RenderError.resources }
            let render = MTLRenderPassDescriptor()
            render.colorAttachments[0].texture = target
            render.colorAttachments[0].storeAction = .store
            guard let encoder = command.makeRenderCommandEncoder(descriptor: render) else { throw RenderError.resources }
            encoder.setRenderPipelineState(pipeline)
            encoder.setFragmentTexture(room, index: 0)
            encoder.setFragmentTexture(table, index: 1)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            encoder.endEncoding()
            command.commit()
            command.waitUntilCompleted()
            guard command.status == .completed else { throw RenderError.resources }
            var pixels = [Float16](repeating: 0, count: 4096)
            pixels.withUnsafeMutableBytes {
                target.getBytes($0.baseAddress!, bytesPerRow: 256, from: region, mipmapLevel: 0)
            }
            for i in 0..<1024 {
                let factors = [gain + Float(i % 32 / 16) / 4, 0.75 + Float(i / 512) / 4, 1.25]
                for c in 0..<3 {
                    let v = Float(frame[offset + (i / 32 * 640 + i % 32) * 4 + 2 - c]) / 255
                    let linear = v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
                    guard abs(Float(pixels[i * 4 + c]) - linear * factors[c]) <= 0.01 else {
                        throw RenderError.badCommand("Room lighting reference")
                    }
                }
            }
            return pixels
        }
        let first = try render(1.5)
        guard try render(1.5, deny: true) == first, try render(0.5) != first else { throw RenderError.resources }
        print("Room HDR lookup, 1024 pixels per pass, denied write retained, valid update recovered")
    }
}
