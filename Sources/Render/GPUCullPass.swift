import Metal
import simd

/// Bounded compute pass wrapper for `GPUCullPlan` (`Shaders/Compute/CullInstances.metal`).
/// Dispatches frustum + LOD-mask culling on the GPU and writes surviving instance indices
/// per batch without CPU scanning/sorting at 65k+ instances.
public final class GPUCullPass {
    public struct Parameters: Equatable, Sendable {
        public let instanceCount: UInt32
        public let batchCount: UInt32
        public let activeLODMask: UInt32
        public let reserved: UInt32

        public init(instanceCount: Int, batchCount: Int, activeLODMask: UInt32 = .max) {
            self.instanceCount = UInt32(max(instanceCount, 0))
            self.batchCount = UInt32(max(batchCount, 0))
            self.activeLODMask = activeLODMask
            self.reserved = 0
        }
    }

    private let pipeline: any MTLComputePipelineState

    public init(device: any MTLDevice, library: any MTLLibrary) throws {
        guard let function = library.makeFunction(name: "aegis_cull_instances") else {
            throw NSError(domain: "AegisGPUCullPass", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "Missing aegis_cull_instances kernel"])
        }
        pipeline = try device.makeComputePipelineState(function: function)
    }

    /// Encodes one GPU culling dispatch using caller-owned buffers sized for `plan`.
    @discardableResult
    public func encode(command: any MTLCommandBuffer,
                       plan: GPUCullPlan,
                       frustum: GPUCullPlan.FrustumPlanes,
                       boundsBuffer: any MTLBuffer,
                       batchBaseOffsetsBuffer: any MTLBuffer,
                       visibleIndicesBuffer: any MTLBuffer,
                       batchCountsBuffer: any MTLBuffer,
                       activeLODMask: UInt32 = .max) -> Bool {
        guard boundsBuffer.length >= plan.instanceBoundsBytes,
              visibleIndicesBuffer.length >= plan.visibleIndexBufferBytes,
              batchBaseOffsetsBuffer.length >= plan.batchCount * MemoryLayout<UInt32>.stride,
              batchCountsBuffer.length >= plan.batchCount * MemoryLayout<UInt32>.stride,
              let encoder = command.makeComputeCommandEncoder() else { return false }

        var params = Parameters(instanceCount: plan.instanceCount, batchCount: plan.batchCount,
                                activeLODMask: activeLODMask)
        var planes = frustum
        encoder.label = "AEGIS GPU frustum cull"
        encoder.setComputePipelineState(pipeline)
        encoder.setBytes(&params, length: MemoryLayout<Parameters>.stride, index: 0)
        encoder.setBytes(&planes, length: MemoryLayout<GPUCullPlan.FrustumPlanes>.stride, index: 1)
        encoder.setBuffer(boundsBuffer, offset: 0, index: 2)
        encoder.setBuffer(batchBaseOffsetsBuffer, offset: 0, index: 3)
        encoder.setBuffer(visibleIndicesBuffer, offset: 0, index: 4)
        encoder.setBuffer(batchCountsBuffer, offset: 0, index: 5)

        let threadWidth = min(max(pipeline.threadExecutionWidth, 1), plan.instanceCount)
        let threadsPerGroup = MTLSize(width: threadWidth, height: 1, depth: 1)
        let grid = MTLSize(width: plan.instanceCount, height: 1, depth: 1)
        encoder.dispatchThreads(grid, threadsPerThreadgroup: threadsPerGroup)
        encoder.endEncoding()
        return true
    }
}
