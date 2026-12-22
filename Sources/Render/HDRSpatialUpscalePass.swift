import Metal
import MetalFX

/// An opt-in HDR MetalFX pass for serial offscreen comparisons.
/// Feed the returned linear HDR texture to the regular output resolve in the same command.
/// If encoding is abandoned without submitting the command, discard this pass and
/// create a new one. An unsubmitted command can still hold the old output and scaler.
public final class HDRSpatialUpscalePass {
    public enum Failure: Error, Equatable {
        case invalidExtent, outputBudgetExceeded, unsupported, allocation
    }

    public let inputWidth: Int
    public let inputHeight: Int
    public let outputWidth: Int
    public let outputHeight: Int
    /// Covers one RGBA16Float output texture before driver alignment. MetalFX scratch
    /// storage and the caller's input and resolve targets are separate.
    public let logicalOutputBytes: Int
    public var requiredInputUsage: MTLTextureUsage { scaler.colorTextureUsage }
    private let output: any MTLTexture
    private let scaler: any MTLFXSpatialScaler
    private var previousCommand: (any MTLCommandBuffer)?

    // The completion callback owns a reference only. Scaler properties are accessed
    // exclusively by the serial encoder, never by the callback.
    private struct ScalerLifetime: @unchecked Sendable {
        let scaler: any MTLFXSpatialScaler
    }

    public convenience init(device: any MTLDevice, inputWidth: Int, inputHeight: Int,
                outputWidth: Int, outputHeight: Int, maximumOutputBytes: Int) throws {
        try self.init(device: device, inputWidth: inputWidth, inputHeight: inputHeight,
                      outputWidth: outputWidth, outputHeight: outputHeight,
                      maximumOutputBytes: maximumOutputBytes) { descriptor in
            guard let output = device.makeTexture(descriptor: descriptor) else { throw Failure.allocation }
            return output
        }
    }

    init(device: any MTLDevice, inputWidth: Int, inputHeight: Int,
         outputWidth: Int, outputHeight: Int, maximumOutputBytes: Int,
         allocate: (MTLTextureDescriptor) throws -> any MTLTexture) throws {
        guard (1...4096).contains(outputWidth), (1...4096).contains(outputHeight),
              (1...outputWidth).contains(inputWidth), (1...outputHeight).contains(inputHeight),
              inputWidth < outputWidth || inputHeight < outputHeight,
              inputWidth * outputHeight == inputHeight * outputWidth else { throw Failure.invalidExtent }
        let bytes = outputWidth * outputHeight * 8
        guard bytes <= maximumOutputBytes else { throw Failure.outputBudgetExceeded }
        guard MTLFXSpatialScalerDescriptor.supportsDevice(device) else { throw Failure.unsupported }
        let descriptor = MTLFXSpatialScalerDescriptor()
        descriptor.inputWidth = inputWidth
        descriptor.inputHeight = inputHeight
        descriptor.outputWidth = outputWidth
        descriptor.outputHeight = outputHeight
        descriptor.colorTextureFormat = ToneMapPass.sceneFormat
        descriptor.outputTextureFormat = ToneMapPass.sceneFormat
        descriptor.colorProcessingMode = .hdr
        guard let scaler = descriptor.makeSpatialScaler(device: device) else { throw Failure.unsupported }
        let texture = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: ToneMapPass.sceneFormat,
            width: outputWidth, height: outputHeight, mipmapped: false)
        texture.storageMode = .private
        texture.usage = [.shaderRead, scaler.outputTextureUsage]
        let output = try allocate(texture)
        output.label = "AEGIS HDR spatial output"
        self.output = output
        self.scaler = scaler
        self.inputWidth = inputWidth
        self.inputHeight = inputHeight
        self.outputWidth = outputWidth
        self.outputHeight = outputHeight
        logicalOutputBytes = bytes
    }

    /// Both encoding and reuse belong on one thread. The previous command must have
    /// completed, and callers must consume the output on the same retaining command.
    public func encode(source: any MTLTexture, command: any MTLCommandBuffer) -> (any MTLTexture)? {
        guard previousCommand == nil || previousCommand?.status == .completed || previousCommand?.status == .error,
              command.status == .notEnqueued, command.retainedReferences,
              command.device === output.device, source.device === output.device,
              source !== output, source.textureType == .type2D, source.sampleCount == 1,
              source.pixelFormat == ToneMapPass.sceneFormat,
              source.width == inputWidth, source.height == inputHeight,
              source.usage.contains(requiredInputUsage) else { return nil }
        scaler.colorTexture = source
        scaler.outputTexture = output
        scaler.inputContentWidth = inputWidth
        scaler.inputContentHeight = inputHeight
        scaler.encode(commandBuffer: command)
        let lifetime = ScalerLifetime(scaler: scaler)
        command.addCompletedHandler { _ in withExtendedLifetime(lifetime) {} }
        previousCommand = command
        return output
    }
}
