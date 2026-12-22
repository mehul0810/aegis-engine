import Foundation
import Metal
import simd

/// Derives local contact visibility from a conventional perspective depth buffer.
/// The caller renders opaque depth first and samples the result on the same retaining, unsubmitted command.
public final class ScreenSpaceContactOcclusionPass {
    public struct Configuration: Sendable {
        let projection: SIMD4<Float>
        let limits: SIMD2<Float>

        /// Scale is the positive X/Y diagonal of the symmetric, non-reversed perspective projection.
        /// Distances are in the same units as the projection. A depth of 1 denotes background.
        public init?(near: Float, far: Float, scale: SIMD2<Float>,
                     radius: Float, maximumDistance: Float) {
            guard near.isFinite, near >= 0.001, far.isFinite, far > near, far <= 65_504,
                  (0.03125...32).contains(scale.x), (0.03125...32).contains(scale.y),
                  (0.05...2).contains(radius),
                  maximumDistance.isFinite, maximumDistance > near, maximumDistance <= min(far, 128)
            else { return nil }
            projection = [scale.x, scale.y, near, far]
            limits = [radius, maximumDistance]
        }
    }

    public static let maximumDimension = 2_048
    public static let maximumPixelCount = 1_048_576
    public static let depthFormat = MTLPixelFormat.depth32Float
    /// Red is visibility. Green is linear view depth, or zero for background and distant geometry.
    public static let outputFormat = MTLPixelFormat.rg16Float

    private struct Uniforms {
        let projection: SIMD4<Float>
        let limits: SIMD2<Float>
    }
    private let pipeline: any MTLRenderPipelineState

    public init(device: any MTLDevice) throws {
        guard let shader = try MetalShaderResources.require().url(forResource: "ContactOcclusion", withExtension: "metal",
                                             subdirectory: "PostProcessing") else { throw RenderError.resources }
        let library = try device.makeLibrary(source: String(contentsOf: shader, encoding: .utf8), options: nil)
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.label = "Screen-space contact occlusion"
        descriptor.vertexFunction = library.makeFunction(name: "contactOcclusionVertex")
        descriptor.fragmentFunction = library.makeFunction(name: "contactOcclusionFragment")
        descriptor.colorAttachments[0].pixelFormat = Self.outputFormat
        pipeline = try device.makeRenderPipelineState(descriptor: descriptor)
    }

    public func encode(depth: any MTLTexture, output: any MTLTexture, configuration: Configuration,
                       command: any MTLCommandBuffer, profiler: SerialRenderPassProfiler? = nil) -> Bool {
        guard depth.pixelFormat == Self.depthFormat, output.pixelFormat == Self.outputFormat,
              depth.textureType == .type2D, output.textureType == .type2D,
              depth.sampleCount == 1, output.sampleCount == 1,
              depth.usage.contains(.shaderRead), output.usage.contains([.renderTarget, .shaderRead]),
              depth.storageMode != .memoryless, output.storageMode != .memoryless,
              depth.width == output.width, depth.height == output.height,
              (1...Self.maximumDimension).contains(depth.width), (1...Self.maximumDimension).contains(depth.height),
              depth.width * depth.height <= Self.maximumPixelCount,
              depth.device === command.device, output.device === command.device,
              pipeline.device === command.device, command.retainedReferences, command.status == .notEnqueued
        else { return false }

        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = output
        pass.colorAttachments[0].loadAction = .dontCare
        pass.colorAttachments[0].storeAction = .store
        guard profiler?.attach(to: pass, command: command) != false,
              let encoder = command.makeRenderCommandEncoder(descriptor: pass) else { return false }
        encoder.label = "Screen-space contact occlusion"
        encoder.setRenderPipelineState(pipeline)
        encoder.setFragmentTexture(depth, index: 0)
        var uniforms = Uniforms(projection: configuration.projection, limits: configuration.limits)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()
        return true
    }
}
