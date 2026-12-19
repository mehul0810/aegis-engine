import simd

/// Fraction of uniform diffuse illumination blocked by one opaque box in local
/// metres. For setup-time baking. Separate blockers may overlap in solid angle.
public struct AxisAlignedDiffuseBlocker: Sendable {
    private let minimum, maximum: SIMD3<Float>
    private let faces: [RectangularLightOpening]

    public init?(center: SIMD3<Float>, halfExtent: SIMD3<Float>) {
        minimum = center - halfExtent
        maximum = center + halfExtent
        var rectangles: [RectangularLightOpening] = []
        for axis in 0..<3 {
            guard minimum[axis] < center[axis], center[axis] < maximum[axis] else { return nil }
            let u = (axis + 1) % 3, v = (axis + 2) % 3
            var halfU = SIMD3<Float>.zero, halfV = SIMD3<Float>.zero
            halfU[u] = halfExtent[u]
            halfV[v] = halfExtent[v]
            for boundary in [minimum[axis], maximum[axis]] {
                var face = center
                face[axis] = boundary
                guard let rectangle = RectangularLightOpening(center: face, halfU: halfU, halfV: halfV)
                else { return nil }
                rectangles.append(rectangle)
            }
        }
        faces = rectangles
    }

    /// A receiver on or inside the box has no exterior visibility query.
    public func occlusion(at point: SIMD3<Float>, normal: SIMD3<Float>) -> Float? {
        guard point.x.isFinite, point.y.isFinite, point.z.isFinite,
              abs(simd_length(SIMD3<Double>(normal)) - 1) <= 0.0001 else { return nil }
        var sum: Float = 0
        var exterior = false
        // Only the near faces of a convex box contribute. Their angular
        // interiors are disjoint, even when the receiving horizon cuts a face.
        for axis in 0..<3 {
            let index: Int
            if point[axis] < minimum[axis] { index = 2 * axis }
            else if point[axis] > maximum[axis] { index = 2 * axis + 1 }
            else { continue }
            exterior = true
            sum += faces[index].diffuseVisibility(at: point, normal: normal)
        }
        return exterior ? min(1, sum) : nil
    }
}
