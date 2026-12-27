import Metal
import simd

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

    /// A one-use dependency on the latest successful update. Holding this
    /// value cannot keep a discarded command or its resources alive.
    public final class Update {
        fileprivate weak var command: (any MTLCommandBuffer)?
        fileprivate init(_ command: any MTLCommandBuffer) { self.command = command }
    }

    private weak var latest: Update?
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
        guard (0..<4).allSatisfy({ parameters[$0].isFinite }) else { return nil }
        let constants = withUnsafeBytes(of: parameters) { Array($0) }
        guard grid.encode(command: command, pipeline: pipeline, group: group,
            textures: [.init(texture, index: 0, width: width, height: height,
                             format: .rgba16Float, access: .write)],
            constants: [.init(index: 0, bytes: constants)], label: "AEGIS HDR lighting lookup") != nil else { return nil }
        // An ordinary raw update also supersedes a pending managed read.
        latest = nil
        return texture
    }

    /// Produce a dependency for one immediate compute reader. As with encode,
    /// use a single encoding owner and keep the command alive until submission.
    /// A refused write does not supersede a previously admitted update.
    public func encodeUpdate(parameters: SIMD4<Float>, command: any MTLCommandBuffer) -> Update? {
        guard encode(parameters: parameters, command: command) != nil else { return nil }
        let update = Update(command)
        latest = update
        return update
    }

    /// The trusted reader takes a read-only RGBA16Float texture at index 0.
    /// All other inputs and outputs are explicit grid bindings. Reject another
    /// pass, command or update before dispatch. A rejected read can be retried
    /// on this command. Abandon the entire command if the read is required
    /// and cannot be encoded. Do not mutate the lookup via external aliases.
    public func encodeRead(after update: Update, command: any MTLCommandBuffer,
                           pipeline: any MTLComputePipelineState, group: MTLSize,
                           buffers: [SerialComputeGrid.BufferBinding],
                           constants: [SerialComputeGrid.InlineBinding] = []) -> SerialComputeGrid.Admission? {
        guard latest === update, update.command === command,
              let receipt = grid.encode(command: command, pipeline: pipeline, group: group,
                buffers: buffers, textures: [.init(texture, index: 0, width: width, height: height,
                                                  format: .rgba16Float, access: .read)],
                constants: constants, label: "AEGIS HDR lookup reader") else { return nil }
        latest = nil
        return receipt
    }
}
