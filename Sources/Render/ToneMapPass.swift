import AegisCore
import Foundation
import Metal

/// A bounded, one-to-one reference resolve from linear HDR into an SDR sRGB render target.
public final class ToneMapPass {
    public struct Exposure: Equatable, Sendable {
        public let stops: Float
        let multiplier: Float

        /// Zero leaves radiance at its authored level. Each stop doubles exposure.
        public init?(stops: Float) {
            guard stops.isFinite, ExposureAdaptation.supportedStops.contains(stops) else { return nil }
            self.stops = stops
            multiplier = exp2f(stops)
        }
    }

    public enum Style: Equatable, Sendable {
        case reference
        case pbrNeutral(exposure: Exposure)
    }

    public static let sceneFormat = MTLPixelFormat.rgba16Float
    public static let outputFormat = MTLPixelFormat.bgra8Unorm_srgb
    private let pipeline: any MTLRenderPipelineState
    private let exposure: Exposure?

    public init(device: any MTLDevice, style: Style = .reference) throws {
        guard let shader = Bundle.module.url(forResource: "ToneMap", withExtension: "metal",
                                             subdirectory: "PostProcessing") else { throw RenderError.resources }
        let fragment: String
        let options: MTLCompileOptions?
        switch style {
        case .reference:
            exposure = nil
            fragment = "tone_map_fragment"
            options = nil
        case let .pbrNeutral(value):
            exposure = value
            fragment = "tone_map_pbr_neutral"
            let strictMath = MTLCompileOptions()
            strictMath.fastMathEnabled = false
            options = strictMath
        }
        let library = try device.makeLibrary(source: String(contentsOf: shader, encoding: .utf8), options: options)
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.label = "HDR → SDR resolve"
        descriptor.vertexFunction = library.makeFunction(name: "tone_map_vertex")
        descriptor.fragmentFunction = library.makeFunction(name: fragment)
        descriptor.colorAttachments[0].pixelFormat = Self.outputFormat
        pipeline = try device.makeRenderPipelineState(descriptor: descriptor)
    }

    public func encode(source: any MTLTexture, output: any MTLTexture,
                       command: any MTLCommandBuffer, exposureOverride: Exposure? = nil) -> Bool {
        encode(source: source, output: output, command: command, exposureOverride: exposureOverride, profiler: nil)
    }

    /// Attach the existing resolve pass to a serial offscreen measurement.
    public func encode(source: any MTLTexture, output: any MTLTexture,
                       command: any MTLCommandBuffer, exposureOverride: Exposure? = nil,
                       profiler: SerialRenderPassProfiler?) -> Bool {
        guard exposureOverride == nil || exposure != nil else { return false }
        // Explicitly reject mismatches; the shader does not scale or sample outside its source.
        guard source.pixelFormat == Self.sceneFormat, output.pixelFormat == Self.outputFormat,
              source.textureType == .type2D, output.textureType == .type2D,
              source.usage.contains(.shaderRead), output.usage.contains(.renderTarget),
              source.width == output.width, source.height == output.height,
              source.device === command.device, output.device === command.device,
              pipeline.device === command.device
        else { return false }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = output
        pass.colorAttachments[0].loadAction = .dontCare
        pass.colorAttachments[0].storeAction = .store
        guard profiler?.attach(to: pass, command: command) != false else { return false }
        guard let render = command.makeRenderCommandEncoder(descriptor: pass) else { return false }
        render.label = "HDR to SDR resolve"
        render.setRenderPipelineState(pipeline)
        render.setFragmentTexture(source, index: 0)
        if var multiplier = (exposureOverride ?? exposure)?.multiplier {
            render.setFragmentBytes(&multiplier, length: MemoryLayout<Float>.size, index: 0)
        }
        render.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        render.endEncoding()
        return true
    }
}
