import AegisCore
import simd

/// Package-only serial reference for one identity-placed skin. Copy after
/// successful GPU completion, before the caller lends the slot again.
/// Vertex correspondence alone never establishes previous visibility.
package struct SkinnedVertexHistory {
    package let positions: [SIMD2<Float>?]
    private let frame: TemporalHistoryFrameKey
    private let generation: UInt64
    private let jitter: SIMD2<Float>

    package init?(frame: TemporalHistoryFrameKey, generation: UInt64,
                  points: [SIMD4<Float>], projection: simd_float4x4, jitter: SIMD2<Float>) {
        guard (1...SceneMesh.vertexLimit).contains(points.count),
              let shift = StreetReferenceRasterShift.matrix(jitter, width: frame.width, height: frame.height)
        else { return nil }
        let matrix = shift * projection
        var result = [SIMD2<Float>?]()
        for p in points {
            let q = matrix * p
            guard p.w == 1, q.x.isFinite, q.y.isFinite, q.z.isFinite, q.w.isFinite else { return nil }
            guard q.w > 0, q.z >= 0, q.z <= q.w else { result.append(nil); continue }
            let x = (q.x/q.w + 1) * Float(frame.width) / 2
            let y = (1 - q.y/q.w) * Float(frame.height) / 2
            result.append(x >= 0 && x < Float(frame.width) && y >= 0 && y < Float(frame.height) ? [x,y] : nil)
        }
        self.frame = frame
        self.generation = generation
        self.jitter = jitter
        positions = result
    }

    /// Previous minus current, top-left pixels, excluding raster jitter.
    /// Increment generation for any change to actor, mesh, bind or vertex order.
    package func motion(from prior: Self?, invalidation: TemporalHistoryResetReason? = nil) -> [SIMD2<Float>?]? {
        guard let prior, prior.generation == generation, prior.positions.count == positions.count,
              TemporalHistoryContract.frameDecision(previous: prior.frame, current: frame,
                  invalidation: invalidation) == .framesCompatible else { return nil }
        return zip(prior.positions,positions).map { old, current in
            guard let old, let current else { return nil }
            return (old-prior.jitter) - (current-jitter)
        }
    }
}
