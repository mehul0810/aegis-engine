import Metal
import MetalFX

/// Metal 4 MetalFX spatial upscaling for a single HDR frame.
///
/// The caller owns render-target creation, residency, queue ordering, presentation, and all
/// resource lifetimes through GPU completion. Keep scaler properties and `encode` calls on one
/// serial render executor. Spatial upscaling does not require temporal history or motion vectors.
@available(macOS 26.0, *)
public final class Metal4SpatialUpscalePass {
    public enum ColorMode: Sendable {
        case perceptualSRGB
        case linearHDR

        fileprivate var pixelFormat: MTLPixelFormat {
            switch self {
            case .perceptualSRGB: .bgra8Unorm_srgb
            case .linearHDR: ToneMapPass.sceneFormat
            }
        }

        fileprivate var metalFXMode: MTLFXSpatialScalerColorProcessingMode {
            switch self {
            case .perceptualSRGB: .perceptual
            case .linearHDR: .hdr
            }
        }

        fileprivate var bytesPerPixel: Int {
            switch self {
            case .perceptualSRGB: 4
            case .linearHDR: 8
            }
        }
    }

    public enum Failure: Error, Equatable {
        case invalidExtent, outputBudgetExceeded, unsupported, allocation
    }

    public let inputWidth: Int
    public let inputHeight: Int
    public let outputWidth: Int
    public let outputHeight: Int
    public let colorMode: ColorMode
    public let logicalOutputBytes: Int
    public var requiredInputUsage: MTLTextureUsage { scaler.colorTextureUsage }
    public var requiredOutputUsage: MTLTextureUsage { scaler.outputTextureUsage }

    private let device: any MTLDevice
    private let scaler: any MTL4FXSpatialScaler
    private let pixelFormat: MTLPixelFormat

    public init(device: any MTLDevice, inputWidth: Int, inputHeight: Int,
                outputWidth: Int, outputHeight: Int, maximumOutputBytes: Int,
                colorMode: ColorMode = .linearHDR) throws {
        guard (1...4096).contains(outputWidth), (1...4096).contains(outputHeight),
              (1...outputWidth).contains(inputWidth), (1...outputHeight).contains(inputHeight),
              inputWidth < outputWidth || inputHeight < outputHeight,
              inputWidth * outputHeight == inputHeight * outputWidth else { throw Failure.invalidExtent }
        let (pixelCount, pixelOverflow) = outputWidth.multipliedReportingOverflow(by: outputHeight)
        let (bytes, byteOverflow) = pixelCount.multipliedReportingOverflow(by: colorMode.bytesPerPixel)
        guard !pixelOverflow, !byteOverflow else { throw Failure.invalidExtent }
        guard bytes <= maximumOutputBytes else { throw Failure.outputBudgetExceeded }
        guard MTLFXSpatialScalerDescriptor.supportsMetal4FX(device) else { throw Failure.unsupported }
        let compilerDescriptor = MTL4CompilerDescriptor()
        compilerDescriptor.label = "AEGIS Metal 4 MetalFX spatial scaler"
        guard let compiler = try? device.makeCompiler(descriptor: compilerDescriptor) else {
            throw Failure.unsupported
        }
        let descriptor = MTLFXSpatialScalerDescriptor()
        descriptor.inputWidth = inputWidth
        descriptor.inputHeight = inputHeight
        descriptor.outputWidth = outputWidth
        descriptor.outputHeight = outputHeight
        descriptor.colorTextureFormat = colorMode.pixelFormat
        descriptor.outputTextureFormat = colorMode.pixelFormat
        descriptor.colorProcessingMode = colorMode.metalFXMode
        guard let scaler = descriptor.makeSpatialScaler(device: device, compiler: compiler) else {
            throw Failure.unsupported
        }
        self.device = device
        self.scaler = scaler
        self.inputWidth = inputWidth
        self.inputHeight = inputHeight
        self.outputWidth = outputWidth
        self.outputHeight = outputHeight
        self.colorMode = colorMode
        pixelFormat = colorMode.pixelFormat
        logicalOutputBytes = bytes
    }

    /// Encodes one spatial upscale into a recording Metal 4 command buffer.
    ///
    /// The input and output must already be resident for this command buffer. The output texture
    /// should include `requiredOutputUsage`; the source should include `requiredInputUsage`.
    /// Callers must retain both textures and the command allocator/residency set until GPU work
    /// completes. The method rejects mismatched dimensions, formats, devices, and texture usages.
    public func encode(source: any MTLTexture, output: any MTLTexture,
                       commandBuffer: any MTL4CommandBuffer) -> Bool {
        guard commandBuffer.device === device,
              source.device === device, output.device === device, source !== output,
              source.textureType == .type2D, output.textureType == .type2D,
              source.sampleCount == 1, output.sampleCount == 1,
              source.pixelFormat == pixelFormat,
              output.pixelFormat == pixelFormat,
              source.width == inputWidth, source.height == inputHeight,
              output.width == outputWidth, output.height == outputHeight,
              source.usage.contains(requiredInputUsage),
              output.usage.contains(requiredOutputUsage) else { return false }
        scaler.colorTexture = source
        scaler.outputTexture = output
        scaler.inputContentWidth = inputWidth
        scaler.inputContentHeight = inputHeight
        scaler.encode(commandBuffer: commandBuffer)
        return true
    }
}

@available(macOS 26.0, *)
public typealias Metal4HDRSpatialUpscalePass = Metal4SpatialUpscalePass
