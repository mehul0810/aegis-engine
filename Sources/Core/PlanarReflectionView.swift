import simd

/// A view of real geometry reflected by one plane in the caller's local coordinates.
/// The transform reverses winding. Keep geometry on the positive side of `clipPlane`.
public struct PlanarReflectionView: Sendable {
    public let viewProjection: simd_float4x4
    public let inverseViewProjection: simd_float4x4
    public let eye: SIMD3<Float>
    /// Unit-normal plane equation in world coordinates. The offset excludes nearby self geometry.
    public let clipPlane: SIMD4<Float>

    public init?(viewProjection: simd_float4x4, eye: SIMD3<Float>, pointOnPlane: SIMD3<Float>,
                 normal: SIMD3<Float>, clipOffset: Float = 0) {
        guard (0..<3).allSatisfy({ eye[$0].isFinite && pointOnPlane[$0].isFinite && normal[$0].isFinite }),
              clipOffset.isFinite, clipOffset >= 0 else { return nil }

        // Scale before normalizing so a valid direction does not overflow when squared.
        let scale = max(abs(normal.x), abs(normal.y), abs(normal.z))
        guard scale > 0 else { return nil }
        let unitNormal = simd_normalize(normal / scale)
        let planeDistance = simd_dot(unitNormal, pointOnPlane)
        let eyeDistance = simd_dot(unitNormal, eye - pointOnPlane)
        guard eyeDistance > clipOffset, eyeDistance.isFinite else { return nil }

        let twiceNormal = 2 * unitNormal
        let reflection = simd_float4x4(columns: (
            SIMD4(SIMD3<Float>(1, 0, 0) - twiceNormal * unitNormal.x, 0),
            SIMD4(SIMD3<Float>(0, 1, 0) - twiceNormal * unitNormal.y, 0),
            SIMD4(SIMD3<Float>(0, 0, 1) - twiceNormal * unitNormal.z, 0),
            SIMD4(twiceNormal * planeDistance, 1)
        ))
        let reflected = viewProjection * reflection
        let inverse = reflected.inverse
        let reflectedEye = eye - twiceNormal * eyeDistance
        let clip = SIMD4(unitNormal, -planeDistance - clipOffset)
        guard (0..<4).allSatisfy({ row in
            clip[row].isFinite && (0..<4).allSatisfy { column in
                reflected[column][row].isFinite && inverse[column][row].isFinite
            }
        }), (0..<3).allSatisfy({ reflectedEye[$0].isFinite }) else { return nil }

        self.viewProjection = reflected
        self.inverseViewProjection = inverse
        self.eye = reflectedEye
        clipPlane = clip
    }
}
