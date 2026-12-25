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

    public init(device: any MTLDevice, inputWidth: Int, inputHeight: Int) throws {
        guard (16...2_048).contains(inputWidth), (16...2_048).contains(inputHeight),
              MTLFXTemporalScalerDescriptor.supportsDevice(device) else {
            throw ProductionFramePipeline.Failure.resourceAllocation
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
        guard colorHDR.width == inputWidth, colorHDR.height == inputHeight,
              depthTexture.width == inputWidth, depthTexture.height == inputHeight,
              velocityTexture.width == inputWidth, velocityTexture.height == inputHeight,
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
        scaler.reset = resetHistory
        scaler.encode(commandBuffer: command)

        return toneMapPass.encodeWithBloom(sourceHDR: reconstructedHDR,
                                           bloomPass: bloomPass,
                                           scratchHalfA: bloomHalfA,
                                           scratchHalfB: bloomHalfB,
                                           compositedHDR: compositedHDR,
                                           output: output,
                                           bloomSettings: bloomSettings,
                                           command: command,
                                           exposureOverride: exposureOverride)
    }
}
