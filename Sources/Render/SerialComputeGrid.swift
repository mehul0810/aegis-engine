import Metal

/// A retaining-command, one-queue serial compute baseline. The caller owns
/// the trusted kernel, live resource leases, queue order, and completion.
/// This contract does not allocate resources or submit commands.
public struct SerialComputeGrid {
    public static let maximumThreads = 1_048_576
    public static let maximumBindingBytes = 512 * 1_024 * 1_024
    public static let maximumArguments = 16
    public static let maximumInlineBytes = 4_096

    public enum Access: Equatable, Sendable { case read, write, readWrite }

    public struct BufferBinding {
        public let buffer: any MTLBuffer
        public let index: Int
        public let offset: Int
        public let minimumBytes: Int
        public let access: Access

        /// The trusted shader owns the layout and accesses only the declared
        /// range. Metal's setBuffer alone does not enforce a byte range.
        public init(_ buffer: any MTLBuffer, index: Int, offset: Int = 0,
                    minimumBytes: Int, access: Access) {
            self.buffer = buffer
            self.index = index
            self.offset = offset
            self.minimumBytes = minimumBytes
            self.access = access
        }
    }

    public struct TextureBinding {
        public let texture: any MTLTexture
        public let index: Int
        public let width: Int
        public let height: Int
        public let format: MTLPixelFormat
        public let access: Access

        public init(_ texture: any MTLTexture, index: Int, width: Int, height: Int,
                    format: MTLPixelFormat, access: Access) {
            self.texture = texture
            self.index = index
            self.width = width
            self.height = height
            self.format = format
            self.access = access
        }
    }

    public struct InlineBinding {
        public let index: Int
        public let bytes: [UInt8]
        public init(index: Int, bytes: [UInt8]) { self.index = index; self.bytes = bytes }
    }

    public struct Admission: Equatable, Sendable {
        public let threads: Int
        /// Sum of distinct bound resource sizes plus inline constants. This is
        /// a dispatch footprint, not new residency or driver scratch usage.
        public let bindingBytes: Int
        public let resourceCount: Int
    }

    /// All dispatches use this grid's fixed extent and queue. Input resources
    /// remain caller-owned and may be reused across successive ordered passes.
    public struct Dispatch {
        public let pipeline: any MTLComputePipelineState
        public let group: MTLSize
        public let buffers: [BufferBinding]
        public let textures: [TextureBinding]
        public let constants: [InlineBinding]
        public let label: String?
        public init(pipeline: any MTLComputePipelineState, group: MTLSize,
                    buffers: [BufferBinding] = [], textures: [TextureBinding] = [],
                    constants: [InlineBinding] = [], label: String? = nil) {
            self.pipeline = pipeline; self.group = group; self.buffers = buffers
            self.textures = textures; self.constants = constants; self.label = label
        }
    }

    public enum BatchOutcome: Equatable, Sendable {
        /// Entire proposal rejected before creating any compute encoder.
        case rejected
        case encoded([Admission])
        /// Encoder creation failed after preflight. Discard the entire
        /// unsubmitted command buffer; this contract cannot roll back an encoder.
        case discardCommand(encodedCount: Int)
    }

    /// A bounded serial submission group. Aggregate binding charges are a
    /// conservative sum of per-dispatch footprints, not distinct residency
    /// bytes. Preflight every request before the first encoder. The caller
    /// must abandon the command on discardCommand and own synchronization.
    public func encodeBatch(command: any MTLCommandBuffer, dispatches: [Dispatch],
                            maximumAggregateThreads: Int = SerialComputeGrid.maximumThreads,
                            maximumAggregateBindingBytes: Int = SerialComputeGrid.maximumBindingBytes) -> BatchOutcome {
        guard (1...Self.maximumArguments).contains(dispatches.count),
              (1...Self.maximumThreads).contains(maximumAggregateThreads),
              (1...Self.maximumBindingBytes).contains(maximumAggregateBindingBytes) else { return .rejected }
        var admitted: [Admission] = []
        var threads = 0, bytes = 0
        for dispatch in dispatches {
            guard dispatch.label.map({ $0.utf8.prefix(129).count <= 128 }) ?? true,
                  let receipt = admission(command: command, pipeline: dispatch.pipeline,
                    group: dispatch.group, buffers: dispatch.buffers, textures: dispatch.textures,
                    constants: dispatch.constants),
                  receipt.threads <= maximumAggregateThreads - threads,
                  receipt.bindingBytes <= maximumAggregateBindingBytes - bytes else { return .rejected }
            threads += receipt.threads
            bytes += receipt.bindingBytes
            admitted.append(receipt)
        }
        for (index, dispatch) in dispatches.enumerated() {
            guard encode(command: command, pipeline: dispatch.pipeline, group: dispatch.group,
                         buffers: dispatch.buffers, textures: dispatch.textures,
                         constants: dispatch.constants, label: dispatch.label) != nil else {
                return .discardCommand(encodedCount: index)
            }
        }
        return .encoded(admitted)
    }

    private let queue: any MTLCommandQueue
    private let extent: MTLSize
    private let bindingLimit: Int

    public init?(queue: any MTLCommandQueue, width: Int, height: Int,
                 maximumBindingBytes: Int = SerialComputeGrid.maximumBindingBytes) {
        guard (1...4_096).contains(width), (1...2_048).contains(height),
              width * height <= Self.maximumThreads,
              (1...Self.maximumBindingBytes).contains(maximumBindingBytes) else { return nil }
        self.queue = queue
        extent = MTLSize(width: width, height: height, depth: 1)
        bindingLimit = maximumBindingBytes
    }

    public func accepts(_ command: any MTLCommandBuffer) -> Bool {
        command.commandQueue === queue && command.retainedReferences && command.status == .notEnqueued
    }

    /// Validate known resource hazards before creating an encoder. Root
    /// textures and standalone buffers only: no heap aliases, views or
    /// IOSurface-backed textures. The caller must additionally ensure distinct
    /// buffer objects do not wrap the same external storage. Shader access
    /// annotations are asserted by the trusted caller, not reflected here.
    public func admission(command: any MTLCommandBuffer, pipeline: any MTLComputePipelineState,
                          group: MTLSize, buffers: [BufferBinding] = [],
                          textures: [TextureBinding] = [], constants: [InlineBinding] = []) -> Admission? {
        guard accepts(command), pipeline.device === queue.device,
              buffers.count <= Self.maximumArguments, textures.count <= Self.maximumArguments,
              constants.count <= Self.maximumArguments,
              (1...Self.maximumArguments).contains(buffers.count + textures.count + constants.count),
              pipeline.maxTotalThreadsPerThreadgroup > 0,
              (1...pipeline.maxTotalThreadsPerThreadgroup).contains(group.width),
              (1...pipeline.maxTotalThreadsPerThreadgroup).contains(group.height),
              group.depth == 1,
              group.width <= pipeline.maxTotalThreadsPerThreadgroup / group.height,
              group.width <= queue.device.maxThreadsPerThreadgroup.width,
              group.height <= queue.device.maxThreadsPerThreadgroup.height else { return nil }

        var bufferIndices = Set<Int>()
        var textureIndices = Set<Int>()
        var resources: [ObjectIdentifier: Access] = [:]
        var bytes = 0

        func charge(_ amount: Int) -> Bool {
            guard amount >= 0, amount <= bindingLimit - bytes else { return false }
            bytes += amount
            return true
        }
        func register(_ resource: any MTLResource, access: Access, size: Int) -> Bool {
            guard resource.device === queue.device, resource.heap == nil,
                  resource.hazardTrackingMode != .untracked, size > 0 else { return false }
            let identity = ObjectIdentifier(resource)
            if let previous = resources[identity] {
                // Even disjoint declared ranges of one writable resource are
                // refused on this conservative baseline; read sharing is fine.
                return previous == .read && access == .read
            }
            guard charge(size) else { return false }
            resources[identity] = access
            return true
        }

        for binding in buffers {
            let buffer = binding.buffer
            guard (0..<Self.maximumArguments).contains(binding.index),
                  bufferIndices.insert(binding.index).inserted,
                  binding.offset >= 0, binding.offset.isMultiple(of: 16),
                  binding.offset <= buffer.length, binding.minimumBytes > 0,
                  binding.minimumBytes <= buffer.length - binding.offset,
                  register(buffer, access: binding.access, size: max(buffer.length, buffer.allocatedSize))
            else { return nil }
        }
        for binding in textures {
            let texture = binding.texture
            let usage: MTLTextureUsage
            switch binding.access {
            case .read: usage = .shaderRead
            case .write: usage = .shaderWrite
            case .readWrite: usage = [.shaderRead, .shaderWrite]
            }
            guard (0..<Self.maximumArguments).contains(binding.index),
                  textureIndices.insert(binding.index).inserted,
                  binding.width > 0, binding.height > 0,
                  texture.width == binding.width, texture.height == binding.height,
                  texture.textureType == .type2D, texture.sampleCount == 1, texture.mipmapLevelCount == 1,
                  texture.pixelFormat == binding.format, texture.usage.contains(usage),
                  !texture.isFramebufferOnly, texture.parent == nil, texture.buffer == nil, texture.iosurface == nil,
                  register(texture, access: binding.access, size: texture.allocatedSize)
            else { return nil }
        }
        var inlineBytes = 0
        for binding in constants {
            guard (0..<Self.maximumArguments).contains(binding.index),
                  bufferIndices.insert(binding.index).inserted,
                  !binding.bytes.isEmpty, binding.bytes.count <= Self.maximumInlineBytes - inlineBytes,
                  charge(binding.bytes.count) else { return nil }
            inlineBytes += binding.bytes.count
        }
        return Admission(threads: extent.width * extent.height, bindingBytes: bytes,
                         resourceCount: resources.count)
    }

    /// Encode only after complete validation. No operation changes queue
    /// ownership or retains a new slot. On nil, no compute encoder is created
    /// (or encoder creation failed); there is no partial dispatch.
    @discardableResult
    public func encode(command: any MTLCommandBuffer, pipeline: any MTLComputePipelineState,
                       group: MTLSize, buffers: [BufferBinding] = [],
                       textures: [TextureBinding] = [], constants: [InlineBinding] = [],
                       label: String? = nil) -> Admission? {
        encodePrepared(command: command, pipeline: pipeline, group: group, buffers: buffers,
                       textures: textures, constants: constants, label: label) {}
    }

    /// Engine-owned scratch preparation after binding/command validation and
    /// encoder creation, e.g. copying a validated private skin slot palette.
    func encodePrepared(command: any MTLCommandBuffer, pipeline: any MTLComputePipelineState,
                        group: MTLSize, buffers: [BufferBinding] = [],
                        textures: [TextureBinding] = [], constants: [InlineBinding] = [],
                        label: String? = nil, prepare: () -> Void) -> Admission? {
        guard label.map({ $0.utf8.prefix(129).count <= 128 }) ?? true,
            let admission = admission(command: command, pipeline: pipeline, group: group,
            buffers: buffers, textures: textures, constants: constants),
            let encoder = command.makeComputeCommandEncoder() else { return nil }
        prepare()
        encoder.label = label
        encoder.setComputePipelineState(pipeline)
        for binding in buffers {
            encoder.setBuffer(binding.buffer, offset: binding.offset, index: binding.index)
        }
        for binding in textures {
            encoder.setTexture(binding.texture, index: binding.index)
        }
        for binding in constants {
            binding.bytes.withUnsafeBytes { bytes in
                // Preflight excludes empty data.
                if let address = bytes.baseAddress {
                    encoder.setBytes(address, length: bytes.count, index: binding.index)
                }
            }
        }
        encoder.dispatchThreads(extent, threadsPerThreadgroup: group)
        encoder.endEncoding()
        return admission
    }
}
