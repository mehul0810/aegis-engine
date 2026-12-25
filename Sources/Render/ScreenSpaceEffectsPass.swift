import Foundation
import Metal
import simd

/// Bounded compute pass running GTAO contact AO, screen-space reflections (SSR),
/// and exponential atmospheric fog + Mie sun scattering driven by `WeatherConsequenceState`.
public final class ScreenSpaceEffectsPass {
    public struct Parameters: Equatable, Sendable {
        public var projection: simd_float4x4
        public var invProjection: simd_float4x4
        public var screenSize: SIMD4<Float>
        public var sunDirAndFog: SIMD4<Float>
        public var fogColorAndHeight: SIMD4<Float>
        public var aoAndSSR: SIMD4<Float>

        public init(projection: simd_float4x4,
                    width: Int,
                    height: Int,
                    viewSpaceSunDirection: SIMD3<Float> = simd_normalize(SIMD3(-0.4, 0.7, 0.5)),
                    fogExtinctionPerMeter: Float = 0.004,
                    fogColor: SIMD3<Float> = SIMD3(0.45, 0.52, 0.62),
                    aoRadiusMeters: Float = 1.2,
                    aoStrength: Float = 1.0,
                    ssrStrength: Float = 0.45,
                    ssrMaxDistanceMeters: Float = 24.0) {
            self.projection = projection
            self.invProjection = projection.inverse
            self.screenSize = SIMD4(Float(width), Float(height), 1.0 / Float(max(width, 1)), 1.0 / Float(max(height, 1)))
            let sun = simd_length_squared(viewSpaceSunDirection) > 1e-6 ? simd_normalize(viewSpaceSunDirection) : SIMD3(0, 1, 0)
            self.sunDirAndFog = SIMD4(sun, max(fogExtinctionPerMeter, 0))
            self.fogColorAndHeight = SIMD4(fogColor, 0.05)
            self.aoAndSSR = SIMD4(max(aoRadiusMeters, 0.1), max(aoStrength, 0),
                                  min(max(ssrStrength, 0), 1), max(ssrMaxDistanceMeters, 1))
        }
    }

    public let width: Int
    public let height: Int
    public let aoTexture: any MTLTexture
    public let ssrTexture: any MTLTexture
    public let outputHDRTexture: any MTLTexture
    private let fullMaskFallback: any MTLTexture

    public var logicalTextureBytes: Int {
        // ao (r16Float=2B) + ssr (rgba16Float=8B) + outputHDR (rgba16Float=8B)
        width * height * (2 + 8 + 8)
    }

    private let gtaoPipeline: any MTLComputePipelineState
    private let ssrPipeline: any MTLComputePipelineState
    private let compositePipeline: any MTLComputePipelineState

    public init(device: any MTLDevice, width: Int, height: Int) throws {
        guard (16...4_096).contains(width), (16...4_096).contains(height) else {
            throw ProductionFramePipeline.Failure.invalidDimensions
        }
        self.width = width
        self.height = height

        func makeTex(_ format: MTLPixelFormat, _ label: String) throws -> any MTLTexture {
            let d = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: format, width: width, height: height, mipmapped: false)
            d.storageMode = .private
            d.usage = [.shaderRead, .shaderWrite]
            guard let tex = device.makeTexture(descriptor: d) else {
                throw ProductionFramePipeline.Failure.resourceAllocation
            }
            tex.label = label
            return tex
        }
        aoTexture = try makeTex(.r16Float, "AEGIS GTAO")
        ssrTexture = try makeTex(.rgba16Float, "AEGIS SSR")
        outputHDRTexture = try makeTex(.rgba16Float, "AEGIS Post-Fog HDR")
        let fbDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .r8Unorm, width: 1, height: 1, mipmapped: false)
        fbDesc.storageMode = .shared
        fbDesc.usage = .shaderRead
        guard let fb = device.makeTexture(descriptor: fbDesc) else {
            throw ProductionFramePipeline.Failure.resourceAllocation
        }
        var white: [UInt8] = [255]
        fb.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, withBytes: &white, bytesPerRow: 1)
        fullMaskFallback = fb

        let source = try MetalShaderResources.Source.screenSpaceEffects.load()
        let library = try device.makeLibrary(source: source, options: nil)
        guard let gtaoFn = library.makeFunction(name: "aegis_gtao_ao"),
              let ssrFn = library.makeFunction(name: "aegis_ssr_trace"),
              let compFn = library.makeFunction(name: "aegis_volumetric_fog_composite") else {
            throw ProductionFramePipeline.Failure.shaderMissing("aegis_gtao/ssr/fog")
        }
        gtaoPipeline = try device.makeComputePipelineState(function: gtaoFn)
        ssrPipeline = try device.makeComputePipelineState(function: ssrFn)
        compositePipeline = try device.makeComputePipelineState(function: compFn)
    }

    @discardableResult
    public func encode(sceneHDR: any MTLTexture,
                       depthTexture: any MTLTexture,
                       parameters: Parameters,
                       ssrMaskTexture: (any MTLTexture)? = nil,
                       command: any MTLCommandBuffer) -> Bool {
        guard sceneHDR.width == width, sceneHDR.height == height,
              depthTexture.width == width, depthTexture.height == height,
              depthTexture.pixelFormat == .depth32Float,
              let encoder = command.makeComputeCommandEncoder() else { return false }

        var params = parameters
        encoder.label = "AEGIS GTAO + SSR + Volumetric Fog"
        func dispatch(_ pipeline: any MTLComputePipelineState) {
            let tw = min(max(pipeline.threadExecutionWidth, 1), width)
            let th = min(max(pipeline.maxTotalThreadsPerThreadgroup / tw, 1), height)
            encoder.dispatchThreads(MTLSize(width: width, height: height, depth: 1),
                                    threadsPerThreadgroup: MTLSize(width: tw, height: th, depth: 1))
        }

        encoder.setBytes(&params, length: MemoryLayout<Parameters>.stride, index: 0)

        encoder.setComputePipelineState(gtaoPipeline)
        encoder.setTexture(depthTexture, index: 0)
        encoder.setTexture(aoTexture, index: 1)
        dispatch(gtaoPipeline)

        encoder.setComputePipelineState(ssrPipeline)
        encoder.setTexture(sceneHDR, index: 0)
        encoder.setTexture(depthTexture, index: 1)
        encoder.setTexture(ssrMaskTexture ?? fullMaskFallback, index: 2)
        encoder.setTexture(ssrTexture, index: 3)
        dispatch(ssrPipeline)

        encoder.setComputePipelineState(compositePipeline)
        encoder.setTexture(sceneHDR, index: 0)
        encoder.setTexture(aoTexture, index: 1)
        encoder.setTexture(ssrTexture, index: 2)
        encoder.setTexture(depthTexture, index: 3)
        encoder.setTexture(outputHDRTexture, index: 4)
        dispatch(compositePipeline)

        encoder.endEncoding()
        return true
    }
}
