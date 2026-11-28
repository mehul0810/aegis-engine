import Foundation
import Metal

/// A bounded, one-to-one reference resolve from linear HDR into an SDR sRGB render target.
public final class ToneMapPass {
    public static let sceneFormat = MTLPixelFormat.rgba16Float
    public static let outputFormat = MTLPixelFormat.bgra8Unorm_srgb
    private let pipeline: any MTLRenderPipelineState

    public init(device: any MTLDevice) throws {
        guard let shader = Bundle.module.url(forResource: "ToneMap", withExtension: "metal",
                                             subdirectory: "PostProcessing") else { throw RenderError.resources }
        let library = try device.makeLibrary(source: String(contentsOf: shader, encoding: .utf8), options: nil)
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.label = "Reference HDR → SDR"
        descriptor.vertexFunction = library.makeFunction(name: "tone_map_vertex")
        descriptor.fragmentFunction = library.makeFunction(name: "tone_map_fragment")
        descriptor.colorAttachments[0].pixelFormat = Self.outputFormat
        pipeline = try device.makeRenderPipelineState(descriptor: descriptor)
    }

    public func encode(source: any MTLTexture, output: any MTLTexture,
                       command: any MTLCommandBuffer) -> Bool {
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
        guard let render = command.makeRenderCommandEncoder(descriptor: pass) else { return false }
        render.setRenderPipelineState(pipeline)
        render.setFragmentTexture(source, index: 0)
        render.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        render.endEncoding()
        return true
    }
}
