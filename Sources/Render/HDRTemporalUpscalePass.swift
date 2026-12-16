import Metal
import MetalFX
import simd

/// Serial, static-world camera reprojection. Depth must cover the opaque scene
/// in Metal's standard [0,1] range. No object or transparent-surface velocity.
/// Recreate on resize or abandoned command. Consume output on the same command.
public final class HDRTemporalUpscalePass {
    public enum Failure: Error, Equatable { case invalidExtent, budget, unsupported, allocation }
    public let inputWidth, inputHeight, outputWidth, outputHeight: Int
    public var requiredInputUsage: MTLTextureUsage { scaler.colorTextureUsage }
    public var requiredDepthUsage: MTLTextureUsage { [.shaderRead, scaler.depthTextureUsage] }
    public private(set) var lastReset = true
    private let scaler: any MTLFXTemporalScaler
    private let pipeline: any MTLComputePipelineState
    private let output: any MTLTexture
    package let motion: any MTLTexture
    private var previous: (command: any MTLCommandBuffer, vp: simd_float4x4)?
    private var discontinuity = true

    private struct Lifetime: @unchecked Sendable {
        let scaler: any MTLFXTemporalScaler
    }

    /// Budget covers logical motion and HDR output storage, excluding driver
    /// scratch space, alignment and caller-owned input textures.
    public init(device: any MTLDevice, inputWidth: Int, inputHeight: Int,
                outputWidth: Int, outputHeight: Int, maximumTextureBytes: Int) throws {
        guard (1...4096).contains(outputWidth), (1...4096).contains(outputHeight),
              inputWidth > 0, inputHeight > 0, inputWidth < outputWidth, inputHeight < outputHeight,
              inputWidth * 2 >= outputWidth, inputWidth * outputHeight == inputHeight * outputWidth
        else { throw Failure.invalidExtent }
        guard outputWidth * outputHeight * 8 + inputWidth * inputHeight * 4 <= maximumTextureBytes
        else { throw Failure.budget }
        guard MTLFXTemporalScalerDescriptor.supportsDevice(device) else { throw Failure.unsupported }
        let info = MTLFXTemporalScalerDescriptor()
        info.inputWidth = inputWidth
        info.inputHeight = inputHeight
        info.outputWidth = outputWidth
        info.outputHeight = outputHeight
        info.colorTextureFormat = .rgba16Float
        info.depthTextureFormat = .depth32Float
        info.motionTextureFormat = .rg16Float
        info.outputTextureFormat = .rgba16Float
        info.isAutoExposureEnabled = false
        info.requiresSynchronousInitialization = true
        guard let effect = info.makeTemporalScaler(device: device) else { throw Failure.unsupported }
        func texture(_ width: Int, _ height: Int, _ format: MTLPixelFormat,
                     _ usage: MTLTextureUsage) throws -> any MTLTexture {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: width,
                                                                        height: height, mipmapped: false)
            descriptor.storageMode = .private
            descriptor.usage = usage
            guard let result = device.makeTexture(descriptor: descriptor) else { throw Failure.allocation }
            return result
        }
        motion = try texture(inputWidth, inputHeight, .rg16Float, [.shaderWrite, effect.motionTextureUsage])
        output = try texture(outputWidth, outputHeight, .rgba16Float, [.shaderRead, effect.outputTextureUsage])
        let options = MTLCompileOptions()
        options.fastMathEnabled = false
        let library = try device.makeLibrary(source: Self.kernel, options: options)
        guard let function = library.makeFunction(name: "cameraReprojection") else { throw Failure.allocation }
        pipeline = try device.makeComputePipelineState(function: function)
        scaler = effect
        self.inputWidth = inputWidth
        self.inputHeight = inputHeight
        self.outputWidth = outputWidth
        self.outputHeight = outputHeight
    }

    /// Pass unjittered view-projection and the applied raster shift in input
    /// pixels (+right,+down). Reset on cuts, rebases or changes to scene content.
    public func encode(source: any MTLTexture, depth: any MTLTexture, viewProjection: simd_float4x4,
                       reset: Bool, jitter: SIMD2<Float> = .zero,
                       command: any MTLCommandBuffer) -> (any MTLTexture)? {
        let clear = reset || discontinuity || previous?.command.status != .completed
        discontinuity = true
        func valid(_ t: any MTLTexture, _ format: MTLPixelFormat, _ usage: MTLTextureUsage) -> Bool {
            t.device === output.device && t.textureType == .type2D && t.sampleCount == 1 &&
                t.width == inputWidth && t.height == inputHeight && !t.isFramebufferOnly &&
                t.pixelFormat == format && t.usage.contains(usage) && t.hazardTrackingMode != .untracked
        }
        func finite(_ matrix: simd_float4x4) -> Bool {
            (0..<4).allSatisfy { column in (0..<4).allSatisfy { matrix[column][$0].isFinite } }
        }
        guard previous == nil || previous?.command.status == .completed || previous?.command.status == .error,
              command.status == .notEnqueued, command.retainedReferences, command.device === output.device,
              valid(source, .rgba16Float, requiredInputUsage), valid(depth, .depth32Float, requiredDepthUsage),
              abs(jitter.x) <= 0.5, abs(jitter.y) <= 0.5, finite(viewProjection),
              viewProjection.determinant.isFinite, viewProjection.determinant != 0 else { return nil }
        var transform = (previous?.vp ?? viewProjection) * viewProjection.inverse
        guard finite(transform), let encoder = command.makeComputeCommandEncoder() else { return nil }
        if clear { transform = matrix_identity_float4x4 }
        var shift = jitter
        encoder.setComputePipelineState(pipeline)
        encoder.setTexture(depth, index: 0)
        encoder.setTexture(motion, index: 1)
        encoder.setBytes(&transform, length: MemoryLayout<simd_float4x4>.stride, index: 0)
        encoder.setBytes(&shift, length: MemoryLayout<SIMD2<Float>>.stride, index: 1)
        encoder.dispatchThreadgroups(MTLSize(width: (inputWidth + 7) / 8, height: (inputHeight + 7) / 8, depth: 1),
                                     threadsPerThreadgroup: MTLSize(width: 8, height: 8, depth: 1))
        encoder.endEncoding()
        scaler.colorTexture = source
        scaler.depthTexture = depth
        scaler.motionTexture = motion
        scaler.outputTexture = output
        scaler.inputContentWidth = inputWidth
        scaler.inputContentHeight = inputHeight
        scaler.motionVectorScaleX = 1
        scaler.motionVectorScaleY = 1
        scaler.isDepthReversed = false
        scaler.preExposure = 1
        scaler.reset = clear
        scaler.jitterOffsetX = jitter.x
        scaler.jitterOffsetY = jitter.y
        scaler.encode(commandBuffer: command)
        let lifetime = Lifetime(scaler: scaler)
        command.addCompletedHandler { _ in withExtendedLifetime(lifetime) {} }
        previous = (command, viewProjection)
        lastReset = clear
        discontinuity = false
        return output
    }

    private static let kernel = """
    #include <metal_stdlib>
    using namespace metal;
    kernel void cameraReprojection(depth2d<float,access::read> depth [[texture(0)]],
        texture2d<half,access::write> motion [[texture(1)]], constant float4x4& transform [[buffer(0)]],
        constant float2& jitter [[buffer(1)]], uint2 p [[thread_position_in_grid]]) {
        if (p.x >= depth.get_width() || p.y >= depth.get_height()) return;
        float2 size = float2(depth.get_width(),depth.get_height());
        float2 ndc = ((float2(p)+0.5-jitter)/size-0.5)*float2(2,-2);
        float4 old = transform * float4(ndc,depth.read(p),1);
        float2 delta = float2(0);
        if (all(isfinite(old)) && old.w > 1e-6) {
            delta = clamp((old.xy/old.w-ndc)*float2(0.5,-0.5)*size,-size,size);
        }
        motion.write(half4(half2(delta),0,0),p);
    }
    """
}
