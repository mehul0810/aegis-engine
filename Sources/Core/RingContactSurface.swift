import simd

/// A circular rail with a round cross section, centered at the local origin.
/// Feed the returned positions and outward normals to a limb or digit solver.
/// This is a contact target, not a collision query against rendered triangles.
public struct RingContactSurface: Equatable, Sendable {
    public typealias Point = SIMD3<Float>
    public let radius: Float
    public let tubeRadius: Float
    public let axis: Point
    private let radial: Point

    /// The radial reference defines zero arc length. Remove its axial component
    /// and refuse nearly parallel directions instead of choosing an arbitrary seam.
    public init?(radius: Float, tubeRadius: Float, axis: Point, radialReference: Point) {
        guard tubeRadius > 0, radius > tubeRadius, (radius + tubeRadius).isFinite,
              radius + tubeRadius > radius, radius - tubeRadius < radius else { return nil }
        let normal = simd_normalize(axis)
        let reference = simd_normalize(radialReference)
        let projected = reference - normal * simd_dot(normal, reference)
        guard simd_length_squared(projected) > 1e-6,
              abs(simd_length_squared(normal) - 1) < 1e-5 else { return nil }
        self.radius = radius
        self.tubeRadius = tubeRadius
        self.axis = normal
        self.radial = simd_normalize(projected)
    }

    public struct Contact: Equatable, Sendable {
        public let position: Point
        public let normal: Point
        /// Direction of increasing arc length, including on the inner surface.
        public let tangent: Point
    }

    /// Signed centerline travel in metres, up to half a revolution each way.
    /// The section angle starts on the outer edge and turns toward the axis.
    public func contact(arcMeters: Float, sectionRadians: Float) -> Contact? {
        // Check the caller's rounded metre value before division. The two
        // endpoints identify the same seam and must yield the same frame.
        let half = Float.pi * radius
        guard arcMeters.isFinite, abs(arcMeters) <= half, abs(sectionRadians) <= .pi else { return nil }
        let angle = arcMeters / radius
        let out = abs(arcMeters) == half ? -radial :
            radial * cos(angle) + simd_cross(axis, radial) * sin(angle)
        let normal = abs(sectionRadians) == .pi ? -out : out * cos(sectionRadians) + axis * sin(sectionRadians)
        let position = out * radius + normal * tubeRadius
        guard position.indices.allSatisfy({ position[$0].isFinite }) else { return nil }
        return Contact(position: position, normal: normal, tangent: simd_cross(axis, out))
    }

    /// Follow the tube up to a moving release boundary, then extend along
    /// its section tangent. The returned position is the pad center. Angles
    /// are signed from the same seam as contact(), without wrapping across it.
    /// The caller chooses the boundary and any subsequent hand translation.
    /// Reject a center reaching or crossing the axis, where the arc tangent
    /// would disappear or reverse.
    public func unwrappedPad(arcMeters: Float, sectionRadians: Float, radius padRadius: Float,
                             releaseAt boundary: Float) -> Contact? {
        let sweep = sectionRadians - boundary
        guard padRadius >= 0, padRadius < radius - tubeRadius,
              abs(sectionRadians) <= .pi, abs(sweep) <= .pi,
              let frame = contact(arcMeters: arcMeters, sectionRadians: boundary) else { return nil }
        let extensionMetres = sweep * (tubeRadius + padRadius)
        let direction = simd_cross(frame.normal, frame.tangent)
        let center = frame.position + frame.normal * padRadius + direction * extensionMetres
        let outward = simd_cross(frame.tangent, axis)
        guard center.indices.allSatisfy({ center[$0].isFinite }),
              simd_dot(center, outward) > 0 else { return nil }
        return Contact(position: center, normal: frame.normal, tangent: frame.tangent)
    }
}
