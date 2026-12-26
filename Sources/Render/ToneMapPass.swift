import AegisCore
import Foundation
import Metal

/// A one-to-one resolve from scene-linear Rec.709 to sRGB or bounded extended linear values.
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
        case agx(exposure: Exposure)
    }

    public static let sceneFormat = MTLPixelFormat.rgba16Float
    public static let outputFormat = MTLPixelFormat.bgra8Unorm_srgb
    private let pipeline: any MTLRenderPipelineState
    private let exposure: Exposure?

    /// Linear headroom is relative to SDR white. The caller owns the
    /// display color space, the capability check and the SDR fallback.
    public struct DisplayTarget: Equatable, Sendable {
        public static let sRGB = DisplayTarget(format: .bgra8Unorm_srgb, headroom: 1)
        public let format: MTLPixelFormat
        public let headroom: Float

        private init(format: MTLPixelFormat, headroom: Float) {
            self.format = format
            self.headroom = headroom
        }

        /// Use the current available headroom, never a display's potential maximum.
        /// A missing, nonfinite or SDR reading always selects the sRGB attachment.
        public static func select(availableHeadroom: Float?) -> Self {
            guard let value = availableHeadroom, value.isFinite, value > 1 else { return .sRGB }
            guard let target = Self(extendedLinearHeadroom: min(value, 8)), target.headroom > 1
            else { return .sRGB }
            return target
        }

        public init?(extendedLinearHeadroom: Float) {
            guard extendedLinearHeadroom.isFinite, (1...8).contains(extendedLinearHeadroom) else { return nil }
            // A rounded-up FP16 white would exceed the supplied display limit.
            let nearest = Float16(extendedLinearHeadroom)
            let limit = Float(nearest) > extendedLinearHeadroom ? nearest.nextDown : nearest
            self.init(format: .rgba16Float, headroom: Float(limit))
        }
    }

    private let display: DisplayTarget?

    public convenience init(device: any MTLDevice, style: Style = .reference) throws {
        try self.init(device: device, style: style, display: nil)
    }

    /// Linear Rec.709 below the shoulder, continuous peak compression above.
    public convenience init(device: any MTLDevice, display: DisplayTarget, exposure: Exposure) throws {
        try self.init(device: device, style: .pbrNeutral(exposure: exposure), display: display)
    }

    private init(device: any MTLDevice, style: Style, display: DisplayTarget?) throws {
        self.display = display

        let fragment: String
        let options: MTLCompileOptions?
        switch style {
        case .reference:
            exposure = nil
            fragment = "tone_map_fragment"
            options = nil
        case let .pbrNeutral(value):
            exposure = value
            fragment = display == nil ? "tone_map_pbr_neutral" : "tone_map_display"
            let strictMath = MTLCompileOptions()
            strictMath.fastMathEnabled = false
            options = strictMath
        case let .agx(value):
            exposure = value
            fragment = display == nil ? "tone_map_agx" : "tone_map_display"
            let strictMath = MTLCompileOptions()
            strictMath.fastMathEnabled = false
            options = strictMath
        }
        let library = try device.makeLibrary(source: MetalShaderResources.Source.toneMap.load(), options: options)
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.label = "HDR display resolve"
        descriptor.vertexFunction = library.makeFunction(name: "tone_map_vertex")
        descriptor.fragmentFunction = library.makeFunction(name: fragment)
        descriptor.colorAttachments[0].pixelFormat = display?.format ?? Self.outputFormat
        pipeline = try device.makeRenderPipelineState(descriptor: descriptor)
    }

    public func encode(source: any MTLTexture, output: any MTLTexture,
                       command: any MTLCommandBuffer, exposureOverride: Exposure? = nil) -> Bool {
        encode(source: source, output: output, command: command, exposureOverride: exposureOverride, profiler: nil)
    }

    /// Chains `HDRBloomPass` -> `ToneMapPass` (e.g. `.agx(...)` or `.pbrNeutral(...)`) on one command buffer.
    @discardableResult
    public func encodeWithBloom(sourceHDR: any MTLTexture,
                                bloomPass: HDRBloomPass,
                                scratchHalfA: any MTLTexture,
                                scratchHalfB: any MTLTexture,
                                compositedHDR: any MTLTexture,
                                output: any MTLTexture,
                                bloomSettings: HDRBloomPass.Settings = .cinematic,
                                command: any MTLCommandBuffer,
                                exposureOverride: Exposure? = nil) -> Bool {
        guard bloomPass.encode(sceneHDR: sourceHDR,
                               scratchHalfA: scratchHalfA,
                               scratchHalfB: scratchHalfB,
                               outputHDR: compositedHDR,
                               settings: bloomSettings,
                               command: command) else { return false }
        return encode(source: compositedHDR, output: output,
                      command: command, exposureOverride: exposureOverride)
    }

    /// Encodes optional 3D LUT color grading (`tone_map_lut3d`) over a tone-mapped target.
    @discardableResult
    public static func encodeLUT3D(device: any MTLDevice,
                                   source: any MTLTexture,
                                   lut: any MTLTexture,
                                   output: any MTLTexture,
                                   blend: Float = 1.0,
                                   command: any MTLCommandBuffer) throws -> Bool {
        // This shader grades normalized SDR RGB only; extended HDR requires
        // its own calibrated grade path. Use a bounded cubic linear UNorm LUT
        // so every texel has finite values and lookup axes share one extent.
        let formats: [MTLPixelFormat] = [.rgba8Unorm, .bgra8Unorm, .rgba8Unorm_srgb, .bgra8Unorm_srgb]
        let textures = [source, lut, output]
        guard command.status == .notEnqueued, command.retainedReferences, device === command.device,
              Set(textures.map { ObjectIdentifier($0) }).count == textures.count,
              textures.allSatisfy({ texture in
                  texture.device === device && texture.sampleCount == 1 &&
                  texture.storageMode != .memoryless && texture.hazardTrackingMode != .untracked &&
                  texture.parent == nil && texture.buffer == nil && texture.heap == nil &&
                  texture.iosurface == nil
              }),
              source.textureType == .type2D, output.textureType == .type2D,
              formats.contains(source.pixelFormat), source.pixelFormat == output.pixelFormat,
              source.usage.contains(.shaderRead), output.usage.contains(.renderTarget),
              lut.textureType == .type3D, lut.pixelFormat == .rgba8Unorm,
              lut.usage.contains(.shaderRead), lut.mipmapLevelCount == 1,
              (2...65).contains(lut.width), lut.height == lut.width, lut.depth == lut.width,
              (1...HDRBloomPass.maximumDimension).contains(source.width),
              (1...HDRBloomPass.maximumDimension).contains(source.height),
              source.width == output.width, source.height == output.height,
              blend.isFinite, (0...1).contains(blend) else { return false }
        let library = try device.makeLibrary(source: MetalShaderResources.Source.toneMap.load(), options: nil)
        let desc = MTLRenderPipelineDescriptor()
        desc.label = "AEGIS 3D LUT Grade"
        desc.vertexFunction = library.makeFunction(name: "tone_map_vertex")
        desc.fragmentFunction = library.makeFunction(name: "tone_map_lut3d")
        desc.colorAttachments[0].pixelFormat = output.pixelFormat
        let lutPipeline = try device.makeRenderPipelineState(descriptor: desc)

        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = output
        pass.colorAttachments[0].loadAction = .dontCare
        pass.colorAttachments[0].storeAction = .store
        guard let encoder = command.makeRenderCommandEncoder(descriptor: pass) else { return false }
        var factor = blend
        encoder.label = "AEGIS 3D LUT Grade"
        encoder.setRenderPipelineState(lutPipeline)
        encoder.setFragmentTexture(source, index: 0)
        encoder.setFragmentTexture(lut, index: 1)
        encoder.setFragmentBytes(&factor, length: MemoryLayout<Float>.stride, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()
        return true
    }

    /// Attach the existing resolve pass to a serial offscreen measurement.
    public func encode(source: any MTLTexture, output: any MTLTexture,
                       command: any MTLCommandBuffer, exposureOverride: Exposure? = nil,
                       profiler: SerialRenderPassProfiler?) -> Bool {
        encodeResolved(source: source, output: output, command: command,
                       exposureOverride: exposureOverride, profiler: profiler, headroomOverride: nil)
    }

    /// Reuse the same extended-format pipeline at a freshly validated lower
    /// headroom without compiling a new pipeline or changing attachment format.
    func encodeDisplay(source: any MTLTexture, output: any MTLTexture,
                       command: any MTLCommandBuffer, exposure: Exposure,
                       target: DisplayTarget) -> Bool {
        guard let display, target.format == display.format,
              target.headroom <= display.headroom else { return false }
        return encodeResolved(source: source, output: output, command: command,
                              exposureOverride: exposure, profiler: nil, headroomOverride: target.headroom)
    }

    private func encodeResolved(source: any MTLTexture, output: any MTLTexture,
                                command: any MTLCommandBuffer, exposureOverride: Exposure?,
                                profiler: SerialRenderPassProfiler?, headroomOverride: Float?) -> Bool {
        guard exposureOverride == nil || exposure != nil else { return false }
        // Extended output shares the input pixel format. Require distinct,
        // non-view attachments rather than sampling the active color target.
        if display?.format == Self.sceneFormat {
            guard source !== output, source.parent == nil, output.parent == nil,
                  source.buffer == nil, output.buffer == nil,
                  source.heap == nil, output.heap == nil,
                  source.iosurface == nil, output.iosurface == nil else { return false }
        }
        // Explicitly reject mismatches; the shader does not scale or sample outside its source.
        guard source.pixelFormat == Self.sceneFormat, output.pixelFormat == (display?.format ?? Self.outputFormat),
              source.sampleCount == 1, output.sampleCount == 1,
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
        render.label = display?.format == Self.sceneFormat ? "Extended linear resolve" : "HDR to SDR resolve"
        render.setRenderPipelineState(pipeline)
        render.setFragmentTexture(source, index: 0)
        if var multiplier = (exposureOverride ?? exposure)?.multiplier {
            render.setFragmentBytes(&multiplier, length: MemoryLayout<Float>.size, index: 0)
        }
        if var headroom = headroomOverride ?? display?.headroom {
            render.setFragmentBytes(&headroom, length: MemoryLayout<Float>.size, index: 1)
        }
        render.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        render.endEncoding()
        return true
    }
}
