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
            self.instanceCount = UInt32(clamping: instanceCount)
            self.batchCount = UInt32(clamping: batchCount)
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
            self.viewportSize = SIMD2(Float(viewportWidth), Float(viewportHeight))
            self.maxMipLevel = UInt32(exactly: maxMipLevel) ?? .max
            self.reserved = 0
        }
    }

    private let resetPipeline: any MTLComputePipelineState
    private let cullPipeline: any MTLComputePipelineState
    private let cullHiZPipeline: (any MTLComputePipelineState)?
    private let finalizePipeline: any MTLComputePipelineState

    public init(device: any MTLDevice, library: any MTLLibrary) throws {
        guard library.device === device,
              let resetFn = library.makeFunction(name: "aegis_reset_cull_counts"),
              MemoryLayout<GPUCullPlan.FrustumPlanes>.stride == 12 * MemoryLayout<SIMD4<Float>>.stride,
              let finalizeFn = library.makeFunction(name: "aegis_finalize_indirect_args") else {
            throw NSError(domain: "AegisGPUCullPass", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "Missing GPU cull kernels in CullInstances.metal"])
        }
        let current = library.makeFunction(name: "aegis_cull_instances_v2")
        let cullFn: any MTLFunction
        if let current {
            cullFn = current
        } else {
            // A legacy caller may still provide the original library. Use
            // the bundled plane layout for ordinary culling in that case,
            // and leave the optional depth path unavailable.
            guard library.makeFunction(name: "aegis_cull_instances") != nil else {
                throw ProductionFramePipeline.Failure.shaderMissing("aegis_cull_instances_v2")
            }
            let options = MTLCompileOptions()
            options.fastMathEnabled = false
            let fallback = try device.makeLibrary(source: MetalShaderResources.Source.cullInstances.load(), options: options)
            guard let function = fallback.makeFunction(name: "aegis_cull_instances_v2") else {
                throw ProductionFramePipeline.Failure.shaderMissing("aegis_cull_instances_v2")
            }
            cullFn = function
        }
        resetPipeline = try device.makeComputePipelineState(function: resetFn)
        cullPipeline = try device.makeComputePipelineState(function: cullFn)
        let depthFn = current == nil ? nil : library.makeFunction(name: "aegis_cull_instances_hiz_v2")
        // Failure of an optional function must leave the ordinary path usable.
        if let depthFn, depthFn.functionType == .kernel {
            cullHiZPipeline = try? device.makeComputePipelineState(function: depthFn)
        } else {
            cullHiZPipeline = nil
        }
        finalizePipeline = try device.makeComputePipelineState(function: finalizeFn)
    }

    /// The batch partition is CPU-authored immutable shared data. Require
    /// nonoverlapping in-bounds ranges before encoding any reset or draw.
    /// The caller must keep these buffers unchanged through GPU completion,
    /// and must not create distinct buffers wrapping the same external bytes.
    private func admits(command: any MTLCommandBuffer, plan: GPUCullPlan,
                        frustum: GPUCullPlan.FrustumPlanes,
                        bounds: any MTLBuffer, offsets: any MTLBuffer,
                        capacities: any MTLBuffer, visible: any MTLBuffer,
                        counts: any MTLBuffer, arguments: any MTLBuffer) -> Bool {
        let buffers = [bounds, offsets, capacities, visible, counts, arguments]
        let batchBytes = plan.batchCount * MemoryLayout<UInt32>.stride
        guard command.status == .notEnqueued, command.retainedReferences,
              resetPipeline.device === command.device,
              Set(buffers.map { ObjectIdentifier($0) }).count == buffers.count,
              buffers.allSatisfy({ $0.device === command.device && $0.heap == nil &&
                  $0.hazardTrackingMode != .untracked }),
              offsets.storageMode == .shared, capacities.storageMode == .shared,
              bounds.length >= plan.instanceBoundsBytes, visible.length >= plan.visibleIndexBufferBytes,
              offsets.length >= batchBytes, capacities.length >= batchBytes, counts.length >= batchBytes,
              arguments.length >= plan.indirectArgumentsBytes,
              [frustum.left, frustum.right, frustum.bottom, frustum.top, frustum.near, frustum.far,
               frustum.leftScale, frustum.rightScale, frustum.bottomScale, frustum.topScale,
               frustum.nearScale, frustum.farScale]
                  .allSatisfy({ p in (0..<4).allSatisfy { p[$0].isFinite } })
        else { return false }
        let starts = offsets.contents().bindMemory(to: UInt32.self, capacity: plan.batchCount)
        let lengths = capacities.contents().bindMemory(to: UInt32.self, capacity: plan.batchCount)
        var ranges: [Range<Int>] = []
        ranges.reserveCapacity(plan.batchCount)
        for index in 0..<plan.batchCount {
            let start = Int(starts[index]), count = Int(lengths[index])
            guard start <= plan.instanceCount, count <= plan.instanceCount - start else { return false }
            if count > 0 { ranges.append(start..<(start + count)) }
        }
        ranges.sort { $0.lowerBound < $1.lowerBound }
        var end = 0
        for range in ranges {
            guard range.lowerBound >= end else { return false }
            end = range.upperBound
        }
        return true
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
        guard admits(command: command, plan: plan, frustum: frustum, bounds: boundsBuffer,
                    offsets: batchBaseOffsetsBuffer, capacities: batchCapacitiesBuffer,
                    visible: visibleIndicesBuffer, counts: batchCountsBuffer, arguments: indirectArgsBuffer),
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
        encoder.memoryBarrier(scope: .buffers)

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
        encoder.memoryBarrier(scope: .buffers)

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

    // Reset and compaction overwrite all three outputs. A buffer-backed
    // texture or a view of one may identify that storage through its parent.
    private func independentDepth(_ texture: any MTLTexture, counts: any MTLBuffer,
                                  visible: any MTLBuffer, arguments: any MTLBuffer) -> Bool {
        var level = texture
        for _ in 0..<16 {
            if let buffer = level.buffer {
                return buffer !== counts && buffer !== visible && buffer !== arguments
            }
            guard let parent = level.parent else { return true }
            level = parent
        }
        return false
    }

    /// Encodes reset -> frustum + LOD + Hi-Z occlusion cull -> indirect arg finalize.
    /// Supply a completed standard-Z MAX pyramid for this exact projection,
    /// viewport and unchanged depth-producing scene. Its full view chain
    /// (up to 16 textures including the source) must be independent of the
    /// output buffers. Do not wrap the same external storage in different
    /// resources. On refusal, use ordinary frustum culling.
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
        guard let cullHiZPipeline,
              hiZPyramid.device === command.device, hiZPyramid.textureType == .type2D,
              hiZPyramid.pixelFormat == .r32Float, hiZPyramid.sampleCount == 1,
              hiZPyramid.usage.contains(.shaderRead), hiZPyramid.storageMode != .memoryless,
              hiZPyramid.hazardTrackingMode != .untracked, !hiZPyramid.isFramebufferOnly,
              independentDepth(hiZPyramid, counts: batchCountsBuffer,
                               visible: visibleIndicesBuffer, arguments: indirectArgsBuffer),
              hiz.viewportSize == SIMD2(Float(hiZPyramid.width), Float(hiZPyramid.height)),
              Int(hiz.maxMipLevel) < hiZPyramid.mipmapLevelCount,
              (0..<4).allSatisfy({ column in (0..<4).allSatisfy { hiz.viewProjection[column][$0].isFinite } }),
              admits(command: command, plan: plan, frustum: frustum, bounds: boundsBuffer,
                    offsets: batchBaseOffsetsBuffer, capacities: batchCapacitiesBuffer,
                    visible: visibleIndicesBuffer, counts: batchCountsBuffer, arguments: indirectArgsBuffer),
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
        encoder.memoryBarrier(scope: .buffers)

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
        encoder.memoryBarrier(scope: .buffers)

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
