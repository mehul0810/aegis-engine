import Dispatch
import Metal

/// Adapt an existing scene traversal to Metal 4 or an ordinary
/// Metal encoder. Use only inside the encoding scope, on one serial executor.
public final class SceneDrawEncoder {
    private let legacy: (any MTLRenderCommandEncoder)?
    private var storage: AnyObject?

    public init(_ encoder: any MTLRenderCommandEncoder) { legacy = encoder }
    @available(macOS 26.0, *)
    fileprivate init(depth: SceneBindings) { storage = depth; legacy = nil }
    fileprivate func finish() { storage = nil }

    @available(macOS 26.0, *)
    private var depth: SceneBindings? { storage as? SceneBindings }

    public func setVertexBuffer(_ buffer: (any MTLBuffer)?, offset: Int, index: Int) {
        if let legacy { legacy.setVertexBuffer(buffer, offset: offset, index: index) }
        else if #available(macOS 26.0, *) { depth?.bind(buffer, offset: offset, index: index) }
    }

    public func setVertexBytes(_ pointer: UnsafeRawPointer, length: Int, index: Int) {
        if let legacy { legacy.setVertexBytes(pointer, length: length, index: index) }
        else if #available(macOS 26.0, *) { depth?.copy(pointer, length: length, index: index) }
    }

    public func setRenderPipelineState(_ pipeline: any MTLRenderPipelineState) {
        if let legacy { legacy.setRenderPipelineState(pipeline) }
        else if #available(macOS 26.0, *), let depth, depth.keep(pipeline, device: pipeline.device) {
            depth.encoder.setRenderPipelineState(pipeline)
        }
    }

    public func setDepthStencilState(_ state: any MTLDepthStencilState) {
        if let legacy { legacy.setDepthStencilState(state) }
        else if #available(macOS 26.0, *), let depth, depth.keep(state, device: state.device) {
            depth.encoder.setDepthStencilState(state)
        }
    }

    public func drawPrimitives(type: MTLPrimitiveType, vertexStart: Int, vertexCount: Int, instanceCount: Int = 1) {
        if let legacy { legacy.drawPrimitives(type: type, vertexStart: vertexStart, vertexCount: vertexCount, instanceCount: instanceCount) }
        else if #available(macOS 26.0, *), let depth, depth.drawAllowed(vertexCount, start: vertexStart) {
            guard instanceCount > 0, UInt32(exactly: instanceCount) != nil else { depth.failed = true; return }
            depth.encoder.drawPrimitives(primitiveType: type, vertexStart: vertexStart,
                                         vertexCount: vertexCount, instanceCount: instanceCount)
        }
    }

    public func drawIndexedPrimitives(type: MTLPrimitiveType, indexCount: Int, indexType: MTLIndexType,
                                      indexBuffer: any MTLBuffer, indexBufferOffset: Int, instanceCount: Int = 1) {
        drawIndexedPrimitives(type: type, indexCount: indexCount, indexType: indexType,
                              indexBuffer: indexBuffer, indexBufferOffset: indexBufferOffset,
                              instanceCount: instanceCount, baseInstance: 0)
    }

    func drawIndexedPrimitives(type: MTLPrimitiveType, indexCount: Int, indexType: MTLIndexType,
                               indexBuffer: any MTLBuffer, indexBufferOffset: Int,
                               instanceCount: Int, baseInstance: Int) {
        if let legacy {
            legacy.drawIndexedPrimitives(type: type, indexCount: indexCount, indexType: indexType,
                indexBuffer: indexBuffer, indexBufferOffset: indexBufferOffset, instanceCount: instanceCount,
                baseVertex: 0, baseInstance: baseInstance)
        } else if #available(macOS 26.0, *), let depth, depth.drawAllowed(indexCount, start: 0) {
            let size = indexType == .uint16 ? 2 : 4
            guard indexBufferOffset >= 0, indexBufferOffset <= indexBuffer.length,
                  indexBufferOffset.isMultiple(of: size), indexCount <= (indexBuffer.length - indexBufferOffset) / size,
                  instanceCount > 0, baseInstance >= 0, instanceCount <= Int(UInt32.max) - baseInstance,
                  depth.add(indexBuffer) else { depth.failed = true; return }
            depth.encoder.drawIndexedPrimitives(primitiveType: type, indexCount: indexCount, indexType: indexType,
                indexBuffer: indexBuffer.gpuAddress + UInt64(indexBufferOffset),
                indexBufferLength: indexCount * size, instanceCount: instanceCount, baseVertex: 0,
                baseInstance: baseInstance)
        }
    }

    func setGraphSampler(_ sampler: any MTLSamplerState) {
        if #available(macOS 26.0, *), let depth {
            guard let table = depth.fragment, depth.keep(sampler, device: sampler.device) else {
                depth.failed = true
                return
            }
            table.setSamplerState(sampler.gpuResourceID, index: 0)
        }
    }

    public func setScissorRect(_ rect: MTLScissorRect) {
        if let legacy { legacy.setScissorRect(rect) }
        else if #available(macOS 26.0, *), let depth { depth.scissor(rect) }
    }
    public func setFragmentBytes(_ pointer: UnsafeRawPointer, length: Int, index: Int) {
        if let legacy { legacy.setFragmentBytes(pointer, length: length, index: index) }
        else if #available(macOS 26.0, *), let depth {
            guard let table = depth.fragment else { depth.failed = true; return }
            depth.copy(pointer, length: length, index: index, destination: table)
        }
    }
    public func setFragmentTexture(_ texture: (any MTLTexture)?, index: Int) {
        if let legacy { legacy.setFragmentTexture(texture, index: index) }
        else if #available(macOS 26.0, *), let depth {
            guard let table = depth.fragment, let texture, (0..<32).contains(index),
                  depth.add(texture) else { depth.failed = true; return }
            table.setTexture(texture.gpuResourceID, index: index)
        }
    }
    public func drawPrimitives(type: MTLPrimitiveType, indirectBuffer: any MTLBuffer, indirectBufferOffset: Int) {
        if let legacy {
            legacy.drawPrimitives(type: type, indirectBuffer: indirectBuffer, indirectBufferOffset: indirectBufferOffset)
        } else if #available(macOS 26.0, *), let depth {
            guard indirectBufferOffset >= 0, indirectBufferOffset.isMultiple(of: 4),
                  indirectBufferOffset <= indirectBuffer.length - MemoryLayout<MTLDrawPrimitivesIndirectArguments>.stride,
                  depth.drawAllowed(1, start: 0), depth.add(indirectBuffer)
            else { depth.failed = true; return }
            depth.encoder.drawPrimitives(primitiveType: type,
                indirectBuffer: indirectBuffer.gpuAddress + UInt64(indirectBufferOffset))
        }
    }
}

@available(macOS 26.0, *)
fileprivate final class SceneBindings {
    let encoder: any MTL4RenderCommandEncoder
    let table: any MTL4ArgumentTable
    let fragment: (any MTL4ArgumentTable)?
    let target: any MTLTexture
    let constants: any MTLBuffer
    let residency: any MTLResidencySet
    var resources: [AnyObject] = []
    private var resident = Set<ObjectIdentifier>()
    var failed = false
    private var cursor = 0
    private var draws = 0

    init(_ encoder: any MTL4RenderCommandEncoder, table: any MTL4ArgumentTable,
         fragment: (any MTL4ArgumentTable)?, target: any MTLTexture, constants: any MTLBuffer, residency: any MTLResidencySet) {
        self.target = target
        self.fragment = fragment
        self.encoder = encoder
        self.table = table
        self.constants = constants
        self.residency = residency
    }

    func scissor(_ rect: MTLScissorRect) {
        guard rect.x >= 0, rect.y >= 0, rect.width > 0, rect.height > 0,
              rect.width <= target.width - rect.x, rect.height <= target.height - rect.y
        else { failed = true; return }
        encoder.setScissorRect(rect)
    }

    func keep(_ resource: AnyObject, device: any MTLDevice) -> Bool {
        guard !failed, device === constants.device, resources.count < 65_536 else { failed = true; return false }
        resources.append(resource)
        return true
    }
    func add(_ resource: any MTLResource) -> Bool {
        if resident.contains(ObjectIdentifier(resource)) { return !failed }
        guard keep(resource, device: resource.device) else { return false }
        resident.insert(ObjectIdentifier(resource))
        residency.addAllocation(resource)
        return true
    }
    func drawAllowed(_ count: Int, start: Int) -> Bool {
        guard !failed, draws < 16_384, count > 0, start >= 0, count <= Int(UInt32.max) - start else {
            failed = true
            return false
        }
        draws += 1
        return true
    }
    func bind(_ buffer: (any MTLBuffer)?, offset: Int, index: Int) {
        guard let buffer, (0..<31).contains(index), (0..<buffer.length).contains(offset), add(buffer) else {
            failed = true
            return
        }
        table.setAddress(buffer.gpuAddress + UInt64(offset), index: index)
    }
    func copy(_ pointer: UnsafeRawPointer, length: Int, index: Int, destination: (any MTL4ArgumentTable)? = nil) {
        guard !failed, (0..<31).contains(index), length > 0, length <= constants.length - cursor else {
            failed = true
            return
        }
        constants.contents().advanced(by: cursor).copyMemory(from: pointer, byteCount: length)
        (destination ?? table).setAddress(constants.gpuAddress + UInt64(cursor), index: index)
        cursor += (length + 255) & ~255
    }
}

/// Serial depth and HDR draws with explicitly resident vertex data. Caller
/// owns buffer bounds relative to the shader and exclusive access to inputs
/// and output. Retire all submitted resources on timeout until completion.
@available(macOS 26.0, *)
public final class SerialMetal4ScenePass {
    public enum Failure: Error, Equatable { case unsupported, invalid, allocation, gpu, timeout, retired }
    private let queue: any MTL4CommandQueue
    private let frame: Metal4Frame?
    init(queue: any MTL4CommandQueue, frame: Metal4Frame) {
        self.queue = queue
        self.frame = frame
    }
    private var retired = false
    private final class Lifetime: @unchecked Sendable {
        let done = DispatchSemaphore(value: 0)
        let resources: [AnyObject]
        var succeeded = false
        init(_ resources: [AnyObject]) { self.resources = resources }
    }

    public init(device: any MTLDevice) throws {
        guard device.supportsFamily(.metal4), let queue = device.makeMTL4CommandQueue()
        else { throw Failure.unsupported }
        self.queue = queue
        frame = nil
    }

    public func render(depth: any MTLTexture, pipeline: any MTLRenderPipelineState,
                       draws: (SceneDrawEncoder) -> Void) throws {
        try submit(color: nil, depth: depth) { encoder in
            encoder.setRenderPipelineState(pipeline)
            draws(encoder)
        }
    }

    public func render(color: any MTLTexture, depth: any MTLTexture, scissor: MTLScissorRect? = nil,
                       draws: (SceneDrawEncoder) -> Void) throws {
        guard color.device === queue.device, color.textureType == .type2D, color.sampleCount == 1,
              color.pixelFormat == .rgba16Float, color.usage.contains(.renderTarget),
              color.storageMode != .memoryless, !color.isFramebufferOnly,
              color.width == depth.width, color.height == depth.height else { throw Failure.invalid }
        try submit(color: color, depth: depth) { encoder in
            if let scissor { encoder.setScissorRect(scissor) }
            draws(encoder)
        }
    }

    private struct Graph {
        let renderer: SceneSnapshotRenderer
        let targets: SceneSnapshotRenderTargetSet
        let output: any MTLTexture
        let clear: MTLClearColor
        let feedback: Metal4SnapshotGraph.Feedback
    }

    func renderGraph(renderer: SceneSnapshotRenderer, targets: SceneSnapshotRenderTargetSet,
                     output: any MTLTexture, clear: MTLClearColor, feedback: Metal4SnapshotGraph.Feedback,
                     draws: (SceneDrawEncoder) -> Void) throws {
        guard frame != nil, targets.device === queue.device else { throw Failure.invalid }
        let graph = Graph(renderer: renderer, targets: targets, output: output, clear: clear, feedback: feedback)
        try submit(color: targets.colorTexture, depth: targets.depthTexture, graph: graph, draws: draws)
    }

    private func submit(color: (any MTLTexture)?, depth: any MTLTexture, graph: Graph? = nil,
                        draws: (SceneDrawEncoder) -> Void) throws {
        guard !retired else { throw Failure.retired }
        let device = queue.device
        guard depth.device === device, depth.textureType == .type2D,
              depth.sampleCount == 1, depth.pixelFormat == .depth32Float, depth.usage.contains(.renderTarget),
              depth.storageMode != .memoryless, !depth.isFramebufferOnly else { throw Failure.invalid }
        let allocator: any MTL4CommandAllocator
        let storage: (any MTLBuffer)?
        if let frame {
            allocator = try frame.beginPass(device: device)
            storage = frame.constants(color: color != nil)
        } else {
            guard let fresh = device.makeCommandAllocator() else { throw Failure.allocation }
            allocator = fresh
            storage = device.makeBuffer(length: (color == nil ? 8 : 16) << 20, options: .storageModeShared)
        }
        defer { frame?.endPass() }
        let desc = MTL4ArgumentTableDescriptor()
        desc.maxBufferBindCount = 31
        desc.initializeBindings = true
        guard let table = try? device.makeArgumentTable(descriptor: desc),
              let residency = try? device.makeResidencySet(descriptor: MTLResidencySetDescriptor()),
              let constants = storage, let cmd = device.makeCommandBuffer()
        else { throw Failure.allocation }
        var execution = graph?.targets.renderGraphSchedule.makeExecution()
        if let graph {
            guard let heap = depth.heap, color?.heap === heap, execution?.enter("scene.opaque") == true else {
                throw Failure.invalid
            }
            residency.addAllocation(heap)
            residency.addAllocation(graph.output)
            desc.maxSamplerStateBindCount = 1
        } else {
            residency.addAllocation(depth)
            if let color { residency.addAllocation(color) }
        }
        let pass = MTL4RenderPassDescriptor()
        let fragment: (any MTL4ArgumentTable)?
        if let color {
            desc.maxTextureBindCount = 32
            fragment = try device.makeArgumentTable(descriptor: desc)
            pass.colorAttachments[0].texture = color
            pass.colorAttachments[0].clearColor = graph?.clear ?? MTLClearColorMake(0, 0, 0, 1)
            pass.colorAttachments[0].loadAction = .clear
            pass.colorAttachments[0].storeAction = .store
        } else { fragment = nil }
        pass.depthAttachment.texture = depth
        pass.depthAttachment.loadAction = .clear
        pass.depthAttachment.storeAction = graph == nil ? .store : .dontCare
        pass.depthAttachment.clearDepth = 1
        residency.addAllocation(constants)
        cmd.beginCommandBuffer(allocator: allocator)
        guard let encoder = cmd.makeRenderCommandEncoder(descriptor: pass, options: []) else {
            cmd.endCommandBuffer()
            throw Failure.allocation
        }
        let bindings = SceneBindings(encoder, table: table, fragment: fragment, target: depth,
                                     constants: constants, residency: residency)
        if let fragment {
            encoder.setArgumentTable(fragment, stages: .fragment)
            if let color { bindings.resources.append(color) }
        }
        encoder.setArgumentTable(table, stages: .vertex)
        let wrapper = SceneDrawEncoder(depth: bindings)
        draws(wrapper)
        wrapper.finish()
        encoder.endEncoding()
        if let graph {
            guard !bindings.failed, let color, execution?.enter("scene.resolve") == true,
                  execution?.isComplete == true else {
                cmd.endCommandBuffer()
                throw Failure.invalid
            }
            guard let resolve = cmd.makeComputeCommandEncoder() else {
                cmd.endCommandBuffer()
                throw Failure.allocation
            }
            // Attachment writes must be visible to the same-queue copy.
            resolve.barrier(afterQueueStages: .fragment, beforeStages: .blit, visibilityOptions: .device)
            resolve.copy(sourceTexture: color, destinationTexture: graph.output)
            resolve.endEncoding()
        }
        residency.commit()
        cmd.useResidencySet(residency)
        cmd.endCommandBuffer()
        guard !bindings.failed else { throw Failure.invalid }
        if let frame {
            if let graph {
                try frame.finishGraph(cmd, resources: [allocator, bindings, graph.renderer, graph.targets, graph.output],
                                      feedback: graph.feedback)
                return
            }
            try frame.submit(cmd, resources: [allocator, bindings, depth])
            return
        }
        let lifetime = Lifetime([queue, cmd, allocator, bindings, depth])
        let options = MTL4CommitOptions()
        options.addFeedbackHandler { feedback in
            lifetime.succeeded = feedback.error == nil
            lifetime.done.signal()
        }
        queue.commit([cmd], options: options)
        guard lifetime.done.wait(timeout: .now() + .seconds(3)) == .success else {
            retired = true
            throw Failure.timeout
        }
        guard lifetime.succeeded else {
            retired = true
            throw Failure.gpu
        }
    }
}
