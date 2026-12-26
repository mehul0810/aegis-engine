import Foundation
import Metal
import MetalFX
import simd

/// Production MetalFX 2× temporal upscale bridge consuming `ProductionForwardV2Pass`
/// HDR color + `depth32Float` + `rg16Float` velocity directly to reconstruct e.g. 1080p -> 4K.
public final class ProductionTemporalUpscalePass {
    public let inputWidth: Int
    public let inputHeight: Int
    public let outputWidth: Int
    public let outputHeight: Int
    public let reconstructedHDR: any MTLTexture
    public let compositedHDR: any MTLTexture
    public let bloomHalfA: any MTLTexture
    public let bloomHalfB: any MTLTexture

    private let scaler: any MTLFXTemporalScaler
    private let bloomPass: HDRBloomPass
    private let toneMapPass: ToneMapPass
    private var previous: (any MTLCommandBuffer)?
    private var discontinuity = true
    public private(set) var lastReset = true

    /// Logical bytes for two output-sized HDR textures and two half-sized
    /// bloom textures. Driver-internal scaler storage is not included.
    public var logicalTextureBytes: Int {
        2 * outputWidth * outputHeight * 8 + 2 * max(1, outputWidth / 2) * max(1, outputHeight / 2) * 8
    }

    /// Call for a camera cut, a skipped frame or a streamed scene discontinuity.
    /// The caller must still retire GPU work before reuse.
    public func invalidateHistory() { discontinuity = true }

    private struct Lifetime: @unchecked Sendable {
        let scaler: any MTLFXTemporalScaler
    }

    public init(device: any MTLDevice, inputWidth: Int, inputHeight: Int,
                maximumTextureBytes: Int = 512 * 1_024 * 1_024) throws {
        guard (16...2_048).contains(inputWidth), (16...2_048).contains(inputHeight),
              MTLFXTemporalScalerDescriptor.supportsDevice(device) else {
            throw ProductionFramePipeline.Failure.resourceAllocation
        }
        let logicalBytes = 2 * (inputWidth * 2) * (inputHeight * 2) * 8
            + 2 * inputWidth * inputHeight * 8
        guard maximumTextureBytes >= logicalBytes else {
            throw ProductionFramePipeline.Failure.budgetExceeded(required: logicalBytes, limit: maximumTextureBytes)
        }
        self.inputWidth = inputWidth
        self.inputHeight = inputHeight
        self.outputWidth = inputWidth * 2
        self.outputHeight = inputHeight * 2

        let desc = MTLFXTemporalScalerDescriptor()
        desc.inputWidth = inputWidth
        desc.inputHeight = inputHeight
        desc.outputWidth = outputWidth
        desc.outputHeight = outputHeight
        desc.colorTextureFormat = .rgba16Float
        desc.depthTextureFormat = .depth32Float
        desc.motionTextureFormat = .rg16Float
        desc.outputTextureFormat = .rgba16Float
        desc.isAutoExposureEnabled = false
        desc.requiresSynchronousInitialization = true
        guard let made = desc.makeTemporalScaler(device: device) else {
            throw ProductionFramePipeline.Failure.resourceAllocation
        }
        scaler = made

        func makeTex(_ w: Int, _ h: Int, _ usage: MTLTextureUsage, _ label: String) throws -> any MTLTexture {
            let td = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .rgba16Float, width: w, height: h, mipmapped: false)
            td.storageMode = .private
            td.usage = usage
            guard let t = device.makeTexture(descriptor: td) else {
                throw ProductionFramePipeline.Failure.resourceAllocation
            }
            t.label = label
            return t
        }
        reconstructedHDR = try makeTex(outputWidth, outputHeight,
                                       [.shaderRead, made.outputTextureUsage], "AEGIS MFX 2x Reconstructed HDR")
        compositedHDR = try makeTex(outputWidth, outputHeight,
                                    [.shaderRead, .shaderWrite], "AEGIS MFX 2x Composited HDR")
        bloomHalfA = try makeTex(max(1, outputWidth / 2), max(1, outputHeight / 2),
                                 [.shaderRead, .shaderWrite], "AEGIS MFX 2x Bloom A")
        bloomHalfB = try makeTex(max(1, outputWidth / 2), max(1, outputHeight / 2),
                                 [.shaderRead, .shaderWrite], "AEGIS MFX 2x Bloom B")

        bloomPass = try HDRBloomPass(device: device)
        toneMapPass = try ToneMapPass(device: device, style: .agx(exposure: ToneMapPass.Exposure(stops: 0)!))
    }

    /// Reconstructs `inputWidth×inputHeight` -> `2×` HDR, then runs Bloom + AgX into `output`.
    @discardableResult
    public func encode(colorHDR: any MTLTexture,
                       depthTexture: any MTLTexture,
                       velocityTexture: any MTLTexture,
                       output: any MTLTexture,
                       jitter: SIMD2<Float> = .zero,
                       resetHistory: Bool = false,
                       bloomSettings: HDRBloomPass.Settings = .cinematic,
                       exposureOverride: ToneMapPass.Exposure? = nil,
                       command: any MTLCommandBuffer) -> Bool {
        // One serial GPU generation at a time: the scaler and scratch are
        // mutable shared state. An abandoned/failing encode invalidates history.
        let clear = resetHistory || discontinuity || previous?.status != .completed
        invalidateHistory()
        let inputs = [colorHDR, depthTexture, velocityTexture, output]
        let all = inputs + [reconstructedHDR, compositedHDR, bloomHalfA, bloomHalfB]
        func input(_ texture: any MTLTexture, _ format: MTLPixelFormat, _ usage: MTLTextureUsage) -> Bool {
            texture.width == inputWidth && texture.height == inputHeight &&
                texture.pixelFormat == format && texture.usage.contains(usage)
        }
        guard previous == nil || previous?.status == .completed || previous?.status == .error,
              command.status == .notEnqueued, command.retainedReferences,
              command.device === reconstructedHDR.device,
              Set(all.map { ObjectIdentifier($0) }).count == all.count,
              inputs.allSatisfy({ texture in
                  texture.device === command.device && texture.textureType == .type2D &&
                  texture.sampleCount == 1 && texture.storageMode != .memoryless &&
                  texture.hazardTrackingMode != .untracked && texture.parent == nil &&
                  texture.buffer == nil && texture.heap == nil && texture.iosurface == nil
              }),
              abs(jitter.x) <= 0.5, abs(jitter.y) <= 0.5,
              !colorHDR.isFramebufferOnly, !depthTexture.isFramebufferOnly, !velocityTexture.isFramebufferOnly,
              input(colorHDR, .rgba16Float, scaler.colorTextureUsage),
              input(depthTexture, .depth32Float, scaler.depthTextureUsage),
              input(velocityTexture, .rg16Float, scaler.motionTextureUsage),
              output.pixelFormat == ToneMapPass.outputFormat, output.usage.contains(.renderTarget),
              output.width == outputWidth, output.height == outputHeight else { return false }

        scaler.colorTexture = colorHDR
        scaler.depthTexture = depthTexture
        scaler.motionTexture = velocityTexture
        scaler.outputTexture = reconstructedHDR
        scaler.jitterOffsetX = jitter.x
        scaler.jitterOffsetY = jitter.y
        scaler.motionVectorScaleX = 1.0
        scaler.motionVectorScaleY = 1.0
        scaler.isDepthReversed = false
        scaler.reset = clear
        scaler.encode(commandBuffer: command)

        let lifetime = Lifetime(scaler: scaler)
        command.addCompletedHandler { _ in withExtendedLifetime(lifetime) {} }
        previous = command
        guard toneMapPass.encodeWithBloom(sourceHDR: reconstructedHDR,
                                           bloomPass: bloomPass,
                                           scratchHalfA: bloomHalfA,
                                           scratchHalfB: bloomHalfB,
                                           compositedHDR: compositedHDR,
                                           output: output,
                                           bloomSettings: bloomSettings,
                                           command: command,
                                           exposureOverride: exposureOverride) else { return false }
        lastReset = clear
        discontinuity = false
        return true
    }
}
