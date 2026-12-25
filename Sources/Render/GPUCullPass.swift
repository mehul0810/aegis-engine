import Metal
import simd

/// Complete bounded GPU-driven frustum culling and indirect draw pipeline matching `GPUCullPlan`.
/// Runs counter reset -> frustum/LOD culling with per-batch capacity clamping -> indirect arg finalize.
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

    public struct HiZParameters: Equatable, Sendable {
        public let viewProjection: simd_float4x4
        public let viewportSize: SIMD2<Float>
        public let maxMipLevel: UInt32
        public let reserved: UInt32

        public init(viewProjection: simd_float4x4, viewportWidth: Int, viewportHeight: Int, maxMipLevel: Int) {
            self.viewProjection = viewProjection
            self.viewportSize = SIMD2(Float(max(viewportWidth, 1)), Float(max(viewportHeight, 1)))
            self.maxMipLevel = UInt32(max(maxMipLevel, 0))
            self.reserved = 0
        }
    }

    private let resetPipeline: any MTLComputePipelineState
    private let cullPipeline: any MTLComputePipelineState
    private let cullHiZPipeline: (any MTLComputePipelineState)?
    private let finalizePipeline: any MTLComputePipelineState

    public init(device: any MTLDevice, library: any MTLLibrary) throws {
        guard let resetFn = library.makeFunction(name: "aegis_reset_cull_counts"),
              let cullFn = library.makeFunction(name: "aegis_cull_instances"),
              let finalizeFn = library.makeFunction(name: "aegis_finalize_indirect_args") else {
            throw NSError(domain: "AegisGPUCullPass", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "Missing GPU cull kernels in CullInstances.metal"])
        }
        resetPipeline = try device.makeComputePipelineState(function: resetFn)
        cullPipeline = try device.makeComputePipelineState(function: cullFn)
        cullHiZPipeline = try library.makeFunction(name: "aegis_cull_instances_hiz")
            .map { try device.makeComputePipelineState(function: $0) }
        finalizePipeline = try device.makeComputePipelineState(function: finalizeFn)
    }

    /// Encodes reset -> cull -> finalize in one compute encoder with strict buffer-size validation.
    /// `indirectArgsBuffer` is ready for direct `drawIndexedPrimitives(..., indirectBuffer:)` submission.
    @discardableResult
    public func encode(command: any MTLCommandBuffer,
                       plan: GPUCullPlan,
                       frustum: GPUCullPlan.FrustumPlanes,
                       boundsBuffer: any MTLBuffer,
                       batchBaseOffsetsBuffer: any MTLBuffer,
                       batchCapacitiesBuffer: any MTLBuffer,
                       visibleIndicesBuffer: any MTLBuffer,
                       batchCountsBuffer: any MTLBuffer,
                       indirectArgsBuffer: any MTLBuffer,
                       activeLODMask: UInt32 = .max) -> Bool {
        let batchUIntBytes = plan.batchCount * MemoryLayout<UInt32>.stride
        guard boundsBuffer.length >= plan.instanceBoundsBytes,
              visibleIndicesBuffer.length >= plan.visibleIndexBufferBytes,
              batchBaseOffsetsBuffer.length >= batchUIntBytes,
              batchCapacitiesBuffer.length >= batchUIntBytes,
              batchCountsBuffer.length >= batchUIntBytes,
              indirectArgsBuffer.length >= plan.indirectArgumentsBytes,
              let encoder = command.makeComputeCommandEncoder() else { return false }

        var params = Parameters(instanceCount: plan.instanceCount, batchCount: plan.batchCount,
                                activeLODMask: activeLODMask)
        var planes = frustum
        encoder.label = "AEGIS GPU frustum cull & indirect args"

        func dispatch1D(_ pipeline: any MTLComputePipelineState, count: Int) {
            let width = min(max(pipeline.threadExecutionWidth, 1), max(count, 1))
            encoder.dispatchThreads(MTLSize(width: count, height: 1, depth: 1),
                                    threadsPerThreadgroup: MTLSize(width: width, height: 1, depth: 1))
        }

        // 1. Reset counters and indirect instance counts
        encoder.setComputePipelineState(resetPipeline)
        encoder.setBytes(&params, length: MemoryLayout<Parameters>.stride, index: 0)
        encoder.setBuffer(batchCountsBuffer, offset: 0, index: 1)
        encoder.setBuffer(indirectArgsBuffer, offset: 0, index: 2)
        dispatch1D(resetPipeline, count: plan.batchCount)

        // 2. Cull instances with per-batch capacity bounds
        encoder.setComputePipelineState(cullPipeline)
        encoder.setBytes(&params, length: MemoryLayout<Parameters>.stride, index: 0)
        encoder.setBytes(&planes, length: MemoryLayout<GPUCullPlan.FrustumPlanes>.stride, index: 1)
        encoder.setBuffer(boundsBuffer, offset: 0, index: 2)
        encoder.setBuffer(batchBaseOffsetsBuffer, offset: 0, index: 3)
        encoder.setBuffer(batchCapacitiesBuffer, offset: 0, index: 4)
        encoder.setBuffer(visibleIndicesBuffer, offset: 0, index: 5)
        encoder.setBuffer(batchCountsBuffer, offset: 0, index: 6)
        dispatch1D(cullPipeline, count: plan.instanceCount)

        // 3. Finalize clamped indirect instance counts
        encoder.setComputePipelineState(finalizePipeline)
        encoder.setBytes(&params, length: MemoryLayout<Parameters>.stride, index: 0)
        encoder.setBuffer(batchCapacitiesBuffer, offset: 0, index: 1)
        encoder.setBuffer(batchCountsBuffer, offset: 0, index: 2)
        encoder.setBuffer(indirectArgsBuffer, offset: 0, index: 3)
        dispatch1D(finalizePipeline, count: plan.batchCount)

        encoder.endEncoding()
        return true
    }

    /// Encodes reset -> frustum + LOD + Hi-Z occlusion cull -> indirect arg finalize.
    @discardableResult
    public func encodeHiZ(command: any MTLCommandBuffer,
                          plan: GPUCullPlan,
                          frustum: GPUCullPlan.FrustumPlanes,
                          hiz: HiZParameters,
                          hiZPyramid: any MTLTexture,
                          boundsBuffer: any MTLBuffer,
                          batchBaseOffsetsBuffer: any MTLBuffer,
                          batchCapacitiesBuffer: any MTLBuffer,
                          visibleIndicesBuffer: any MTLBuffer,
                          batchCountsBuffer: any MTLBuffer,
                          indirectArgsBuffer: any MTLBuffer,
                          activeLODMask: UInt32 = .max) -> Bool {
        let batchUIntBytes = plan.batchCount * MemoryLayout<UInt32>.stride
        guard let cullHiZPipeline,
              hiZPyramid.pixelFormat == .r32Float,
              boundsBuffer.length >= plan.instanceBoundsBytes,
              visibleIndicesBuffer.length >= plan.visibleIndexBufferBytes,
              batchBaseOffsetsBuffer.length >= batchUIntBytes,
              batchCapacitiesBuffer.length >= batchUIntBytes,
              batchCountsBuffer.length >= batchUIntBytes,
              indirectArgsBuffer.length >= plan.indirectArgumentsBytes,
              let encoder = command.makeComputeCommandEncoder() else { return false }

        var params = Parameters(instanceCount: plan.instanceCount, batchCount: plan.batchCount,
                                activeLODMask: activeLODMask)
        var planes = frustum
        var hizParams = hiz
        encoder.label = "AEGIS GPU frustum + Hi-Z cull"

        func dispatch1D(_ pipeline: any MTLComputePipelineState, count: Int) {
            let width = min(max(pipeline.threadExecutionWidth, 1), max(count, 1))
            encoder.dispatchThreads(MTLSize(width: count, height: 1, depth: 1),
                                    threadsPerThreadgroup: MTLSize(width: width, height: 1, depth: 1))
        }

        encoder.setComputePipelineState(resetPipeline)
        encoder.setBytes(&params, length: MemoryLayout<Parameters>.stride, index: 0)
        encoder.setBuffer(batchCountsBuffer, offset: 0, index: 1)
        encoder.setBuffer(indirectArgsBuffer, offset: 0, index: 2)
        dispatch1D(resetPipeline, count: plan.batchCount)

        encoder.setComputePipelineState(cullHiZPipeline)
        encoder.setBytes(&params, length: MemoryLayout<Parameters>.stride, index: 0)
        encoder.setBytes(&planes, length: MemoryLayout<GPUCullPlan.FrustumPlanes>.stride, index: 1)
        encoder.setBytes(&hizParams, length: MemoryLayout<HiZParameters>.stride, index: 2)
        encoder.setBuffer(boundsBuffer, offset: 0, index: 3)
        encoder.setBuffer(batchBaseOffsetsBuffer, offset: 0, index: 4)
        encoder.setBuffer(batchCapacitiesBuffer, offset: 0, index: 5)
        encoder.setBuffer(visibleIndicesBuffer, offset: 0, index: 6)
        encoder.setBuffer(batchCountsBuffer, offset: 0, index: 7)
        encoder.setTexture(hiZPyramid, index: 0)
        dispatch1D(cullHiZPipeline, count: plan.instanceCount)

        encoder.setComputePipelineState(finalizePipeline)
        encoder.setBytes(&params, length: MemoryLayout<Parameters>.stride, index: 0)
        encoder.setBuffer(batchCapacitiesBuffer, offset: 0, index: 1)
        encoder.setBuffer(batchCountsBuffer, offset: 0, index: 2)
        encoder.setBuffer(indirectArgsBuffer, offset: 0, index: 3)
        dispatch1D(finalizePipeline, count: plan.batchCount)

        encoder.endEncoding()
        return true
    }
}
