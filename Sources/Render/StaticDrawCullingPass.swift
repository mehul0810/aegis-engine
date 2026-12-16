import AegisCore
import Metal
import simd

/// Per-view static clip test for non-indexed draws starting at vertex zero.
/// Bind matching vertex data and issue one indirect draw per box, in order.
/// This skips geometry outside the frustum without a CPU visibility readback.
public final class StaticDrawCullingPass {
    public static let maximumCount = 65_536
    public static let stride = MemoryLayout<MTLDrawPrimitivesIndirectArguments>.stride

    public struct Box: Sendable {
        fileprivate let low: SIMD4<UInt32>
        fileprivate let high: SIMD4<UInt32>

        /// Bounds must contain all rendered vertices in the matrix's input space.
        /// The caller must supply a matching buffer containing vertexCount vertices.
        public init?(minimum: SIMD3<Float>, maximum: SIMD3<Float>, vertexCount: Int) {
            self.init(minimum:minimum, maximum:maximum, vertexCount:vertexCount, coarseVertexCount:vertexCount)
        }

        /// A distant triangle draw uses a complete prefix of the same vertex buffer.
        /// Keep silhouettes and all required surfaces within that prefix.
        public init?(minimum: SIMD3<Float>, maximum: SIMD3<Float>, vertexCount: Int, coarseVertexCount: Int) {
            guard StaticClipBounds(minimum: minimum, maximum: maximum) != nil,
                  vertexCount > 0, coarseVertexCount > 0, coarseVertexCount <= vertexCount,
                  coarseVertexCount == vertexCount || (coarseVertexCount % 3 == 0 && vertexCount % 3 == 0),
                  let count = UInt32(exactly: vertexCount) else { return nil }
            low = [minimum.x.bitPattern, minimum.y.bitPattern, minimum.z.bitPattern, count]
            high = [maximum.x.bitPattern, maximum.y.bitPattern, maximum.z.bitPattern, UInt32(coarseVertexCount)]
        }
    }

    private let pipeline: any MTLComputePipelineState

    public init(device: any MTLDevice) throws {
        let options = MTLCompileOptions()
        if #available(macOS 15, *) { options.mathMode = .safe }
        else { options.fastMathEnabled = false }
        let library = try device.makeLibrary(source: Self.source, options: options)
        guard let function = library.makeFunction(name: "staticFrustum") else { throw RenderError.resources }
        pipeline = try device.makeComputePipelineState(function: function)
    }

    /// Call between passes. Every invocation has independent tracked buffers
    /// retained by the caller's command. Consume on that command before commit.
    /// On nil use direct draws. No draw has been encoded by this method.
    public func encode(command: any MTLCommandBuffer, boxes: [Box], matrix: simd_float4x4) -> (any MTLBuffer)? {
        encode(command:command, boxes:boxes, matrix:matrix, lod:.zero)
    }

    /// Select a coarse prefix only beyond the nearest point on the world-space box.
    /// Share the same eye and threshold across shadow, mirror and main passes.
    public func encode(command: any MTLCommandBuffer, boxes: [Box], matrix: simd_float4x4,
                       eye: SIMD3<Float>, coarseBeyond: Float) -> (any MTLBuffer)? {
        guard eye.x.isFinite, eye.y.isFinite, eye.z.isFinite,
              coarseBeyond.isFinite, coarseBeyond > 0 else { return nil }
        return encode(command:command, boxes:boxes, matrix:matrix, lod:SIMD4(eye,coarseBeyond))
    }

    private func encode(command: any MTLCommandBuffer, boxes: [Box], matrix: simd_float4x4,
                        lod: SIMD4<Float>) -> (any MTLBuffer)? {
        guard command.device === pipeline.device, command.retainedReferences, command.status == .notEnqueued,
              (1...Self.maximumCount).contains(boxes.count),
              MemoryLayout<Box>.stride == 32, Self.stride == 16 else { return nil }
        for column in 0..<4 {
            for row in 0..<4 where !matrix[column][row].isFinite { return nil }
        }
        let input = boxes.withUnsafeBytes { bytes in
            command.device.makeBuffer(bytes: bytes.baseAddress!, length: bytes.count, options: .storageModeShared)
        }
        guard let input,
              let output = command.device.makeBuffer(length: boxes.count * Self.stride, options: .storageModeShared),
              let encoder = command.makeComputeCommandEncoder() else { return nil }
        var transform = matrix
        encoder.label = "Static frustum indirect draws"
        encoder.setComputePipelineState(pipeline)
        encoder.setBuffer(input, offset: 0, index: 0)
        encoder.setBuffer(output, offset: 0, index: 1)
        encoder.setBytes(&transform, length: MemoryLayout<simd_float4x4>.stride, index: 2)
        var count = UInt32(boxes.count)
        encoder.setBytes(&count, length: MemoryLayout<UInt32>.stride, index: 3)
        var parameters = lod
        encoder.setBytes(&parameters, length: MemoryLayout<SIMD4<Float>>.stride, index: 4)
        let width = pipeline.threadExecutionWidth
        let groups = MTLSize(width: (boxes.count + width - 1) / width, height: 1, depth: 1)
        encoder.dispatchThreadgroups(groups, threadsPerThreadgroup: MTLSize(width: width, height: 1, depth: 1))
        encoder.endEncoding()
        return output
    }

    // Mirror StaticClipBounds, including the cancellation guard and Metal's [0,w] depth.
    private static let source = """
    #include <metal_stdlib>
    using namespace metal;
    kernel void staticFrustum(device const uint4 *boxes [[buffer(0)]],
                              device uint4 *draws [[buffer(1)]],
                              constant float4x4 &m [[buffer(2)]],
                              constant uint &count [[buffer(3)]],
                              constant float4 &lod [[buffer(4)]],
                              uint i [[thread_position_in_grid]]) {
        if (i >= count) return;
        float3 lo = as_type<float4>(boxes[2*i]).xyz;
        float3 hi = as_type<float4>(boxes[2*i+1]).xyz;
        float4 low = m[3], high = low, magnitude = abs(low);
        for (uint k=0; k<3; ++k) {
            float4 a = m[k]*lo[k], b = m[k]*hi[k];
            low += min(a,b);
            high += max(a,b);
            magnitude += max(abs(a),abs(b));
        }
        float margin = max(1.f, max(max(magnitude.x,magnitude.y),max(magnitude.z,magnitude.w))) * 0x1p-19f;
        float w = high.w + margin;
        bool outside = all(isfinite(magnitude)) && (any(low.xyz > w) ||
                       any(high.xy < -w) || high.z < -margin);
        uint vertices = boxes[2*i].w;
        if (lod.w > 0 && vertices != boxes[2*i+1].w) {
            float d = distance(lod.xyz, clamp(lod.xyz,lo,hi));
            if (isfinite(d) && d > lod.w) vertices = boxes[2*i+1].w;
        }
        draws[i] = uint4(vertices, outside ? 0u : 1u, 0u, 0u);
    }
    """
}
