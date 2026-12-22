import Foundation
import Metal
import simd

/// Renders a bounded linear-light sky into a color attachment before opaque geometry.
/// This is a sky gradient with an optional sun disc, not atmospheric scattering.
public final class ProceduralSkyPass {
    public struct Configuration: Sendable {
        fileprivate var forward, right, up, zenith, horizon, ground, sun, sunColor: SIMD4<Float>

        /// Directions must be an orthonormal camera basis and a unit sun direction.
        /// Colors are linear radiance in 0...1000. A zero sun color disables the disc.
        /// Sun halo strength controls an authored wide aureole around the disc.
        public init?(forward: SIMD3<Float>, right: SIMD3<Float>, up: SIMD3<Float>,
                     verticalFieldOfView: Float, aspectRatio: Float,
                     zenith: SIMD3<Float>, horizon: SIMD3<Float>, ground: SIMD3<Float>,
                     sunDirection: SIMD3<Float>, sunColor: SIMD3<Float>, sunAngularRadius: Float,
                     sunHaloStrength: Float = 0) {
            func unit(_ v: SIMD3<Float>) -> Bool {
                v.x.isFinite && v.y.isFinite && v.z.isFinite && abs(simd_length_squared(v) - 1) < 0.001
            }
            func validColor(_ c: SIMD3<Float>) -> Bool {
                [c.x, c.y, c.z].allSatisfy { $0.isFinite && (0...1000).contains($0) }
            }
            guard unit(forward), unit(right), unit(up), unit(sunDirection),
                  abs(simd_dot(forward, right)) < 0.001, abs(simd_dot(forward, up)) < 0.001,
                  abs(simd_dot(right, up)) < 0.001,
                  verticalFieldOfView.isFinite, (0.05...3.0).contains(verticalFieldOfView),
                  aspectRatio.isFinite, (0.05...20).contains(aspectRatio),
                  sunAngularRadius.isFinite, (0.002...0.2).contains(sunAngularRadius),
                  sunHaloStrength.isFinite, (0...1).contains(sunHaloStrength),
                  validColor(zenith), validColor(horizon), validColor(ground), validColor(sunColor)
            else { return nil }
            let t = tan(verticalFieldOfView * 0.5)
            self.forward = SIMD4(forward, 0)
            self.right = SIMD4(right, 0)
            self.up = SIMD4(up, t * aspectRatio)
            self.zenith = SIMD4(zenith, t)
            self.horizon = SIMD4(horizon, 0)
            self.ground = SIMD4(ground, 0)
            self.sun = SIMD4(sunDirection, cos(sunAngularRadius))
            self.sunColor = SIMD4(sunColor, sunHaloStrength)
        }
    }

    private let pipeline: any MTLRenderPipelineState
    private let colorFormat: MTLPixelFormat
    public init(device: any MTLDevice, colorFormat: MTLPixelFormat) throws {
        guard colorFormat == .rgba16Float || colorFormat == .bgra8Unorm_srgb,
              let shader = try MetalShaderResources.require().url(forResource: "ProceduralSky", withExtension: "metal",
                                               subdirectory: "PostProcessing") else { throw RenderError.resources }
        let library = try device.makeLibrary(source: String(contentsOf: shader, encoding: .utf8), options: nil)
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = library.makeFunction(name: "proceduralSkyVertex")
        descriptor.fragmentFunction = library.makeFunction(name: "proceduralSkyFragment")
        descriptor.colorAttachments[0].pixelFormat = colorFormat
        pipeline = try device.makeRenderPipelineState(descriptor: descriptor)
        self.colorFormat = colorFormat
    }

    private func draw(encoder: any MTLRenderCommandEncoder, output: any MTLTexture,
                      configuration: Configuration) {
        encoder.setRenderPipelineState(pipeline)
        var uniforms = configuration
        uniforms.forward.w = Float(output.width)
        uniforms.right.w = Float(output.height)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<Configuration>.stride, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
    }

    private func valid(_ output: any MTLTexture) -> Bool {
        output.device === pipeline.device && output.pixelFormat == colorFormat &&
        output.textureType == .type2D && output.sampleCount == 1 &&
        output.usage.contains(.renderTarget) && output.storageMode != .memoryless &&
        (1...4096).contains(output.width) && (1...4096).contains(output.height)
    }

    /// Encode before geometry on a frame-owned command. The next scene pass
    /// must load the existing color attachment.
    @discardableResult
    public func encode(output: any MTLTexture, configuration: Configuration,
                       frame: SceneSnapshotFrame) throws -> Bool {
        guard valid(output) else { return false }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = output
        pass.colorAttachments[0].loadAction = .dontCare
        pass.colorAttachments[0].storeAction = .store
        return try frame.withRenderCommandEncoder(descriptor: pass) { encoder in
            guard encoder.device === pipeline.device else { return false }
            draw(encoder: encoder, output: output, configuration: configuration)
            return true
        }
    }

    /// The command retains the target until completion. Output is completely overwritten.
    public func encode(output: any MTLTexture, configuration: Configuration, command: any MTLCommandBuffer) -> Bool {
        guard valid(output), output.device === command.device,
              command.retainedReferences, command.status == .notEnqueued else { return false }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = output
        pass.colorAttachments[0].loadAction = .dontCare
        pass.colorAttachments[0].storeAction = .store
        guard let encoder = command.makeRenderCommandEncoder(descriptor: pass) else { return false }
        draw(encoder: encoder, output: output, configuration: configuration)
        encoder.endEncoding()
        return true
    }
}
