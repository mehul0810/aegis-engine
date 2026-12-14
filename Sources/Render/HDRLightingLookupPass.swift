import Metal
import simd

/// Serial compute admission shared by the lookup and skinning passes.
/// Bindings stay typed and private to each pass. The caller must either commit
/// the retaining command on the original queue or abandon it before submission.
/// Only completion or error retires submitted work. Never cancel a live slot.
package struct SerialComputeGrid {
    private let queue: any MTLCommandQueue
    private let extent: MTLSize

    package init?(queue: any MTLCommandQueue, width: Int, height: Int) {
        guard (1...4096).contains(width), (1...2048).contains(height),
              width * height <= 1_048_576 else { return nil }
        self.queue = queue
        extent = MTLSize(width: width, height: height, depth: 1)
    }

    package func accepts(_ command: any MTLCommandBuffer) -> Bool {
        command.commandQueue === queue && command.retainedReferences && command.status == .notEnqueued
    }

    func dispatch(_ encoder: any MTLComputeCommandEncoder, group: MTLSize) {
        encoder.dispatchThreads(extent, threadsPerThreadgroup: group)
    }
}

/// Updates one linear HDR lighting lookup from a caller-authored Metal kernel.
/// A retaining command on the supplied queue owns both the update and its reads.
public final class HDRLightingLookupPass {
    public enum Failure: Error, Equatable {
        case invalidExtent, budgetExceeded, invalidKernel, allocation
    }

    public static let maximumDimension = 2_048
    public static let maximumLogicalBytes = 8 * 1_024 * 1_024
    public let width: Int
    public let height: Int
    /// One RGBA16Float texture before driver alignment.
    public let logicalBytes: Int

    private let grid: SerialComputeGrid
    private let texture: any MTLTexture
    private let pipeline: any MTLComputePipelineState
    private let group: MTLSize

    /// The trusted kernel writes one texel per grid thread to an RGBA16Float
    /// texture at index 0 and reads a float4 at buffer index 0. Coordinates,
    /// lighting policy and sampling are defined by the caller's shaders.
    public init(queue: any MTLCommandQueue, kernel: any MTLFunction,
                width: Int, height: Int, maximumTextureBytes: Int) throws {
        guard (1...Self.maximumDimension).contains(width),
              (1...Self.maximumDimension).contains(height) else { throw Failure.invalidExtent }
        let bytes = width * height * 8
        guard bytes <= Self.maximumLogicalBytes, bytes <= maximumTextureBytes else { throw Failure.budgetExceeded }
        guard let grid = SerialComputeGrid(queue: queue, width: width, height: height) else {
            throw Failure.invalidExtent
        }
        let device = queue.device
        guard kernel.device === device, kernel.functionType == .kernel else { throw Failure.invalidKernel }

        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float,
            width: width, height: height, mipmapped: false)
        descriptor.storageMode = .private
        descriptor.hazardTrackingMode = .tracked
        descriptor.usage = [.shaderRead, .shaderWrite]
        let pipeline = try device.makeComputePipelineState(function: kernel)
        guard let texture = device.makeTexture(descriptor: descriptor) else { throw Failure.allocation }
        texture.label = "AEGIS HDR lighting lookup"
        let threads = min(16, pipeline.threadExecutionWidth, pipeline.maxTotalThreadsPerThreadgroup)
        group = MTLSize(width: threads, height: min(8, pipeline.maxTotalThreadsPerThreadgroup / threads), depth: 1)
        self.grid = grid
        self.pipeline = pipeline
        self.texture = texture
        self.width = width
        self.height = height
        logicalBytes = bytes
    }

    /// Encode from one thread. Read the returned texture on this command after
    /// the update. Multiple commands may be in flight on the same queue. The
    /// lookup is reused at every update and does not retain prior contents.
    public func encode(parameters: SIMD4<Float>, command: any MTLCommandBuffer) -> (any MTLTexture)? {
        guard grid.accepts(command), (0..<4).allSatisfy({ parameters[$0].isFinite }),
              let encoder = command.makeComputeCommandEncoder() else { return nil }
        var uniforms = parameters
        encoder.label = "AEGIS HDR lighting lookup"
        encoder.setComputePipelineState(pipeline)
        encoder.setTexture(texture, index: 0)
        encoder.setBytes(&uniforms, length: MemoryLayout<SIMD4<Float>>.stride, index: 0)
        grid.dispatch(encoder, group: group)
        encoder.endEncoding()
        return texture
    }
}
