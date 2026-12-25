import Metal
import MetalFX
import simd

/// Indexed opaque motion uses the same library and instance layout as the
/// depth producer. No caller-owned geometry is admitted through this path.
struct SceneSnapshotMotion {
    struct Draw {
        let vertices, target, previous, previousTarget, indices: any MTLBuffer
        let count: Int
        let instance, oldInstance: SceneSnapshotInstanceUniform
    }

    private let pipeline: any MTLRenderPipelineState
    private let depthState: any MTLDepthStencilState

    init?(device: any MTLDevice, library: (any MTLLibrary)?, color: MTLPixelFormat) {
        guard color == .rgba16Float, let library,
              MTLFXTemporalScalerDescriptor.supportsDevice(device),
              let vertex = library.makeFunction(name: "street_snapshot_motion_vertex"),
              let fragment = library.makeFunction(name: "street_snapshot_motion_fragment") else { return nil }
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = vertex
        descriptor.fragmentFunction = fragment
        descriptor.colorAttachments[0].pixelFormat = .rg16Float
        descriptor.depthAttachmentPixelFormat = .depth32Float
        let equal = MTLDepthStencilDescriptor()
        equal.depthCompareFunction = .equal
        equal.isDepthWriteEnabled = false
        guard let pipeline = try? device.makeRenderPipelineState(descriptor: descriptor),
              let depthState = device.makeDepthStencilState(descriptor: equal) else { return nil }
        self.pipeline = pipeline
        self.depthState = depthState
    }

    func encode(_ draws: [Draw], current: SceneSnapshotCameraUniform, previous: SceneSnapshotCameraUniform,
                jitter: SIMD2<Float>, depth: any MTLTexture, motion: any MTLTexture,
                command: any MTLCommandBuffer) -> Bool {
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = motion
        pass.colorAttachments[0].loadAction = .load
        pass.colorAttachments[0].storeAction = .store
        pass.depthAttachment.texture = depth
        pass.depthAttachment.loadAction = .load
        pass.depthAttachment.storeAction = .store
        guard let encoder = command.makeRenderCommandEncoder(descriptor: pass) else { return false }
        defer { encoder.endEncoding() }
        encoder.label = "Snapshot surface motion"
        encoder.setRenderPipelineState(pipeline)
        encoder.setDepthStencilState(depthState)
        var raster = current.rasterized(jitter: jitter, width: motion.width, height: motion.height)
        var prior = previous
        let cameraBytes = MemoryLayout<SceneSnapshotCameraUniform>.stride
        encoder.setVertexBytes(&raster, length: cameraBytes, index: 6)
        encoder.setVertexBytes(&prior, length: cameraBytes, index: 7)
        var sizeAndJitter = SIMD4<Float>(Float(motion.width), Float(motion.height), jitter.x, jitter.y)
        encoder.setFragmentBytes(&sizeAndJitter, length: MemoryLayout<SIMD4<Float>>.stride, index: 0)
        for draw in draws {
            encoder.setVertexBuffer(draw.vertices, offset: 0, index: 0)
            encoder.setVertexBuffer(draw.target, offset: 0, index: 1)
            encoder.setVertexBuffer(draw.previous, offset: 0, index: 2)
            encoder.setVertexBuffer(draw.previousTarget, offset: 0, index: 3)
            var instance = draw.instance, old = draw.oldInstance
            let bytes = MemoryLayout<SceneSnapshotInstanceUniform>.stride
            encoder.setVertexBytes(&instance, length: bytes, index: 4)
            encoder.setVertexBytes(&old, length: bytes, index: 5)
            encoder.drawIndexedPrimitives(type: .triangle, indexCount: draw.count, indexType: .uint16,
                                          indexBuffer: draw.indices, indexBufferOffset: 0)
        }
        return true
    }
}
