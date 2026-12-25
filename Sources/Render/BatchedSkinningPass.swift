import Foundation
import Metal
import simd

/// Batched GPU skeletal skinning pass supporting hero-scale meshes (up to 131,072+ vertices)
/// and pose-space corrective blendshape deltas matching `ProductionFramePipeline.Vertex` output.
public final class BatchedSkinningPass {
    public struct VertexInput: Equatable, Sendable {
        public var position: SIMD4<Float>
        public var normal: SIMD4<Float>
        public var uv: SIMD4<Float>
        public var joints: SIMD4<UInt16>
        public var weights: SIMD4<Float>

        public init(position: SIMD3<Float>, normal: SIMD3<Float>, uv: SIMD2<Float> = .zero,
                    joints: SIMD4<UInt16> = .zero, weights: SIMD4<Float> = SIMD4(1, 0, 0, 0)) {
            self.position = SIMD4(position, 1)
            self.normal = SIMD4(simd_length_squared(normal) > 1e-8 ? simd_normalize(normal) : SIMD3(0, 1, 0), 0)
            self.uv = SIMD4(uv.x, uv.y, 0, 0)
            self.joints = joints
            self.weights = weights
        }
    }

    public struct Dispatch: Equatable, Sendable {
        public let vertexCount: UInt32
        public let paletteBase: UInt32
        public let correctiveWeightBits: UInt32
        public let outputBase: UInt32

        public init(vertexCount: Int, paletteBase: Int = 0, correctiveWeight: Float = 0, outputBase: Int = 0) {
            self.vertexCount = UInt32(max(vertexCount, 0))
            self.paletteBase = UInt32(max(paletteBase, 0))
            self.correctiveWeightBits = correctiveWeight.isFinite ? correctiveWeight.bitPattern : 0
            self.outputBase = UInt32(max(outputBase, 0))
        }
    }

    private let pipeline: any MTLComputePipelineState

    public init(device: any MTLDevice) throws {
        let source = try MetalShaderResources.Source.batchedSkinning.load()
        let library = try device.makeLibrary(source: source, options: nil)
        guard let fn = library.makeFunction(name: "aegis_batched_skin") else {
            throw ProductionFramePipeline.Failure.shaderMissing("aegis_batched_skin")
        }
        pipeline = try device.makeComputePipelineState(function: fn)
    }

    @discardableResult
    public func encode(command: any MTLCommandBuffer,
                       dispatches: [Dispatch],
                       restVerticesBuffer: any MTLBuffer,
                       paletteBuffer: any MTLBuffer,
                       correctiveDeltasBuffer: any MTLBuffer,
                       outputVerticesBuffer: any MTLBuffer) -> Bool {
        guard !dispatches.isEmpty,
              let encoder = command.makeComputeCommandEncoder() else { return false }
        encoder.label = "AEGIS Batched GPU Skinning"
        encoder.setComputePipelineState(pipeline)
        encoder.setBuffer(restVerticesBuffer, offset: 0, index: 1)
        encoder.setBuffer(paletteBuffer, offset: 0, index: 2)
        encoder.setBuffer(correctiveDeltasBuffer, offset: 0, index: 3)
        encoder.setBuffer(outputVerticesBuffer, offset: 0, index: 4)

        for var d in dispatches {
            let count = Int(d.vertexCount)
            guard count > 0,
                  count * MemoryLayout<VertexInput>.stride <= restVerticesBuffer.length,
                  (Int(d.outputBase) + count) * MemoryLayout<ProductionFramePipeline.Vertex>.stride <= outputVerticesBuffer.length else {
                encoder.endEncoding()
                return false
            }
            encoder.setBytes(&d, length: MemoryLayout<Dispatch>.stride, index: 0)
            let tw = min(max(pipeline.threadExecutionWidth, 1), count)
            encoder.dispatchThreads(MTLSize(width: count, height: 1, depth: 1),
                                    threadsPerThreadgroup: MTLSize(width: tw, height: 1, depth: 1))
        }
        encoder.endEncoding()
        return true
    }
}
