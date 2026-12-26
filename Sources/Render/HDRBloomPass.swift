import Metal
import simd

/// End-to-end bounded HDR bloom compute pass wrapping `hdr_bloom_prefilter`,
/// separable 9-tap `hdr_bloom_blur` (horizontal + vertical), and `hdr_bloom_composite`.
/// Output feeds directly into `ToneMapPass(style: .agx(...))` or `.pbrNeutral(...)`.
public final class HDRBloomPass {
    public static let maximumDimension = 16_384
    public struct Settings: Equatable, Sendable {
        public let threshold: Float
        public let knee: Float
        public let intensity: Float
        public let compositeStrength: Float

        public static let cinematic = Settings(threshold: 1.0, knee: 0.5, intensity: 0.65, compositeStrength: 0.35)!

        public init?(threshold: Float, knee: Float, intensity: Float, compositeStrength: Float) {
            guard threshold.isFinite, knee.isFinite, intensity.isFinite, compositeStrength.isFinite,
                  (0...65_504).contains(threshold), (0.0001...65_504).contains(knee),
                  intensity >= 0, compositeStrength >= 0,
                  intensity <= 8, compositeStrength <= 4 else { return nil }
            self.threshold = threshold
            self.knee = knee
            self.intensity = intensity
            self.compositeStrength = compositeStrength
        }
    }

    private let prefilterPipeline: any MTLComputePipelineState
    private let blurPipeline: any MTLComputePipelineState
    private let compositePipeline: any MTLComputePipelineState

    public init(device: any MTLDevice) throws {
        let library = try device.makeLibrary(source: MetalShaderResources.Source.toneMap.load(), options: nil)
        guard let prefilterFn = library.makeFunction(name: "hdr_bloom_prefilter"),
              let blurFn = library.makeFunction(name: "hdr_bloom_blur"),
              let compositeFn = library.makeFunction(name: "hdr_bloom_composite") else {
            throw NSError(domain: "AegisHDRBloomPass", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "Missing bloom compute kernels in ToneMap.metal"])
        }
        prefilterPipeline = try device.makeComputePipelineState(function: prefilterFn)
        blurPipeline = try device.makeComputePipelineState(function: blurFn)
        compositePipeline = try device.makeComputePipelineState(function: compositeFn)
    }

    /// Encodes prefilter (half-res), separable H/V blur (half-res), and additive composite (full-res).
    @discardableResult
    public func encode(sceneHDR: any MTLTexture,
                       scratchHalfA: any MTLTexture,
                       scratchHalfB: any MTLTexture,
                       outputHDR: any MTLTexture,
                       settings: Settings = .cinematic,
                       command: any MTLCommandBuffer) -> Bool {
        // The four dispatches use read/write pairs in a single encoder.
        // Distinct standalone, tracked resources avoid hidden overlap and
        // untracked inter-dispatch hazards; reject before mutating the command.
        let textures = [sceneHDR, scratchHalfA, scratchHalfB, outputHDR]
        guard command.status == .notEnqueued, command.retainedReferences,
              prefilterPipeline.device === command.device,
              Set(textures.map { ObjectIdentifier($0) }).count == textures.count,
              textures.allSatisfy({ texture in
                  texture.device === command.device && texture.textureType == .type2D &&
                  texture.sampleCount == 1 && texture.pixelFormat == .rgba16Float &&
                  texture.storageMode != .memoryless && texture.hazardTrackingMode != .untracked &&
                  texture.parent == nil && texture.buffer == nil && texture.heap == nil &&
                  texture.iosurface == nil && (1...Self.maximumDimension).contains(texture.width) &&
                  (1...Self.maximumDimension).contains(texture.height)
              }),
              sceneHDR.usage.contains(.shaderRead), outputHDR.usage.contains(.shaderWrite),
              scratchHalfA.usage.isSuperset(of: [.shaderRead, .shaderWrite]),
              scratchHalfB.usage.isSuperset(of: [.shaderRead, .shaderWrite]),
              sceneHDR.width == outputHDR.width, sceneHDR.height == outputHDR.height,
              scratchHalfA.width == max(1, sceneHDR.width / 2),
              scratchHalfA.height == max(1, sceneHDR.height / 2),
              scratchHalfA.width == scratchHalfB.width, scratchHalfA.height == scratchHalfB.height,
              let encoder = command.makeComputeCommandEncoder() else { return false }

        encoder.label = "AEGIS HDR bloom"
        func dispatch(_ pipeline: any MTLComputePipelineState, width: Int, height: Int) {
            let w = min(max(pipeline.threadExecutionWidth, 1), max(width, 1))
            let h = min(max(pipeline.maxTotalThreadsPerThreadgroup / w, 1), max(height, 1))
            encoder.dispatchThreads(MTLSize(width: width, height: height, depth: 1),
                                    threadsPerThreadgroup: MTLSize(width: w, height: h, depth: 1))
        }

        // 1. Prefilter -> scratchHalfA
        var prefilterParams = SIMD4<Float>(settings.threshold, settings.knee, settings.intensity, 0)
        encoder.setComputePipelineState(prefilterPipeline)
        encoder.setTexture(sceneHDR, index: 0)
        encoder.setTexture(scratchHalfA, index: 1)
        encoder.setBytes(&prefilterParams, length: MemoryLayout<SIMD4<Float>>.stride, index: 0)
        dispatch(prefilterPipeline, width: scratchHalfA.width, height: scratchHalfA.height)
        encoder.memoryBarrier(scope: .textures)

        // 2. Horizontal blur: scratchHalfA -> scratchHalfB
        var horizontal = SIMD2<Int32>(1, 0)
        encoder.setComputePipelineState(blurPipeline)
        encoder.setTexture(scratchHalfA, index: 0)
        encoder.setTexture(scratchHalfB, index: 1)
        encoder.setBytes(&horizontal, length: MemoryLayout<SIMD2<Int32>>.stride, index: 0)
        dispatch(blurPipeline, width: scratchHalfB.width, height: scratchHalfB.height)
        encoder.memoryBarrier(scope: .textures)

        // 3. Vertical blur: scratchHalfB -> scratchHalfA
        var vertical = SIMD2<Int32>(0, 1)
        encoder.setTexture(scratchHalfB, index: 0)
        encoder.setTexture(scratchHalfA, index: 1)
        encoder.setBytes(&vertical, length: MemoryLayout<SIMD2<Int32>>.stride, index: 0)
        dispatch(blurPipeline, width: scratchHalfA.width, height: scratchHalfA.height)
        encoder.memoryBarrier(scope: .textures)

        // 4. Composite: sceneHDR + scratchHalfA -> outputHDR
        var strength = settings.compositeStrength
        encoder.setComputePipelineState(compositePipeline)
        encoder.setTexture(sceneHDR, index: 0)
        encoder.setTexture(scratchHalfA, index: 1)
        encoder.setTexture(outputHDR, index: 2)
        encoder.setBytes(&strength, length: MemoryLayout<Float>.stride, index: 0)
        dispatch(compositePipeline, width: outputHDR.width, height: outputHDR.height)

        encoder.endEncoding()
        return true
    }
}
