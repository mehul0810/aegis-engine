import Dispatch
import Metal

/// Opt-in serial bridge for a completed HDR or perceptual sRGB frame. The scene producer
/// must finish before resolve. The returned texture is independent per call,
/// ready for use by a subsequent retaining command on any queue of this device.
/// This path intentionally trades overlap for unambiguous cross-queue ordering.
@available(macOS 26.0, *)
public final class SerialMetal4SpatialPass {
    public enum Failure: Error, Equatable {
        case unsupported, invalidInput, allocation, gpu, timeout, retired
    }

    private let pass: Metal4SpatialUpscalePass
    private let queue: any MTL4CommandQueue
    private var retired = false
    public var inputWidth: Int { pass.inputWidth }
    public var inputHeight: Int { pass.inputHeight }
    public var outputWidth: Int { pass.outputWidth }
    public var outputHeight: Int { pass.outputHeight }
    public var requiredInputUsage: MTLTextureUsage { pass.requiredInputUsage }
    package var requiredOutputUsage: MTLTextureUsage { pass.requiredOutputUsage }
    public private(set) var lastGPUTimeMS: Double?

    // Metal 4 doesn't retain encoded resources. The handler keeps every
    // submission object alive even after a timeout. Only the handler writes
    // the result, and the serial caller reads it only after the signal.
    private final class Submission: @unchecked Sendable {
        let done = DispatchSemaphore(value: 0)
        var succeeded = false
        var duration: Double?
        let resources: [AnyObject]
        init(_ resources: [AnyObject]) { self.resources = resources }
    }

    public convenience init(device: any MTLDevice, inputWidth: Int, inputHeight: Int,
                            outputWidth: Int, outputHeight: Int, maximumOutputBytes: Int) throws {
        try self.init(device: device, inputWidth: inputWidth, inputHeight: inputHeight,
                      outputWidth: outputWidth, outputHeight: outputHeight,
                      maximumOutputBytes: maximumOutputBytes, colorMode: .linearHDR)
    }

    package init(device: any MTLDevice, inputWidth: Int, inputHeight: Int,
                outputWidth: Int, outputHeight: Int, maximumOutputBytes: Int,
                colorMode: Metal4SpatialUpscalePass.ColorMode) throws {
        guard device.supportsFamily(.metal4) else { throw Failure.unsupported }
        pass = try Metal4SpatialUpscalePass(device: device, inputWidth: inputWidth, inputHeight: inputHeight,
            outputWidth: outputWidth, outputHeight: outputHeight, maximumOutputBytes: maximumOutputBytes,
            colorMode: colorMode)
        guard let queue = device.makeMTL4CommandQueue() else { throw Failure.unsupported }
        self.queue = queue
    }

    /// Keep calls on one serial executor. On timeout, discard this pass and
    /// retire the source without overwriting it. It may still be in GPU use.
    public func resolve(source: any MTLTexture) throws -> any MTLTexture {
        try resolve(source: source, frame: nil)
    }

    /// Scheduled output becomes usable after the frame's next GPU dependency.
    public func resolve(source: any MTLTexture, frame: Metal4Frame?) throws -> any MTLTexture {
        try resolve(source: source, frame: frame, target: nil, keeping: [])
    }

    // The lab owns dedicated, ledger-backed targets. It must finish the
    // previous read before reuse and retire the whole pair on timeout.
    package func resolve(source: any MTLTexture, into target: any MTLTexture, keeping owner: AnyObject) throws {
        _ = try resolve(source: source, frame: nil, target: target, keeping: [owner])
    }

    private func resolve(source: any MTLTexture, frame: Metal4Frame?, target: (any MTLTexture)?,
                         keeping resources: [AnyObject]) throws -> any MTLTexture {
        lastGPUTimeMS = nil
        guard !retired else { throw Failure.retired }
        let device = queue.device
        guard source.device === device, source.textureType == .type2D,
              source.width == inputWidth, source.height == inputHeight,
              source.sampleCount == 1, source.pixelFormat == pass.colorMode.pixelFormat,
              source.usage.contains(requiredInputUsage), !source.isFramebufferOnly,
              source.storageMode != .memoryless else { throw Failure.invalidInput }

        let output: any MTLTexture
        if let target {
            guard target.device === device, target !== source, target.textureType == .type2D,
                  target.width == outputWidth, target.height == outputHeight,
                  target.sampleCount == 1, target.pixelFormat == pass.colorMode.pixelFormat,
                  target.storageMode == .private, !target.isFramebufferOnly,
                  target.parent == nil, target.heap == nil, target.buffer == nil, target.iosurface == nil,
                  source.parent == nil, source.heap == nil, source.buffer == nil, source.iosurface == nil,
                  target.usage.contains(pass.requiredOutputUsage) else { throw Failure.invalidInput }
            output = target
        } else {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: pass.colorMode.pixelFormat,
                width: outputWidth, height: outputHeight, mipmapped: false)
            descriptor.storageMode = .private
            descriptor.usage = [.shaderRead, pass.requiredOutputUsage]
            guard let fresh = device.makeTexture(descriptor: descriptor) else { throw Failure.allocation }
            output = fresh
        }
        let descriptor = MTLResidencySetDescriptor()
        descriptor.initialCapacity = 2
        guard let residency = try? device.makeResidencySet(descriptor: descriptor),
              let command = device.makeCommandBuffer() else { throw Failure.allocation }
        let allocator: any MTL4CommandAllocator
        if let frame {
            allocator = try frame.beginPass(device: device)
        } else {
            guard let fresh = device.makeCommandAllocator() else { throw Failure.allocation }
            allocator = fresh
        }
        defer { frame?.endPass() }
        residency.addAllocation(source)
        residency.addAllocation(output)
        residency.commit()
        command.beginCommandBuffer(allocator: allocator)
        command.useResidencySet(residency)
        let encoded = pass.encode(source: source, output: output, commandBuffer: command)
        command.endCommandBuffer()
        guard encoded else { throw Failure.invalidInput }

        if let frame {
            try frame.submit(command, resources: [pass, source, output, residency, allocator])
            return output
        }
        let submission = Submission([queue, pass, source, output, residency, allocator, command] + resources)
        let options = MTL4CommitOptions()
        options.addFeedbackHandler { feedback in
            submission.succeeded = feedback.error == nil
            let duration = (feedback.gpuEndTime - feedback.gpuStartTime) * 1000
            if duration.isFinite && duration > 0 { submission.duration = duration }
            submission.done.signal()
        }
        queue.commit([command], options: options)
        guard submission.done.wait(timeout: .now() + .seconds(3)) == .success else {
            retired = true
            throw Failure.timeout
        }
        guard submission.succeeded else {
            retired = true
            throw Failure.gpu
        }
        lastGPUTimeMS = submission.duration
        return output
    }
}
