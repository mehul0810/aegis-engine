import Foundation
import simd

/// A double-sided planar rectangle used to measure diffuse visibility from a point.
public struct RectangularLightOpening: Sendable {
    private let center, halfU, halfV: SIMD3<Float>

    /// Half axes describe the center-to-edge vectors. They must be finite,
    /// nonzero and perpendicular to within 0.00001 in normalized dot product.
    public init?(center: SIMD3<Float>, halfU: SIMD3<Float>, halfV: SIMD3<Float>) {
        guard center.x.isFinite, center.y.isFinite, center.z.isFinite,
              halfU.x.isFinite, halfU.y.isFinite, halfU.z.isFinite,
              halfV.x.isFinite, halfV.y.isFinite, halfV.z.isFinite else { return nil }
        let u = SIMD3<Double>(halfU), v = SIMD3<Double>(halfV)
        let lengths = sqrt(simd_dot(u, u)) * sqrt(simd_dot(v, v))
        guard lengths > 0, abs(simd_dot(u, v)) <= 0.00001 * lengths else { return nil }
        self.center = center
        self.halfU = halfU
        self.halfV = halfV
    }

    /// Returns the Lambertian cosine integral over the visible solid angle,
    /// divided by pi. Both sides of the rectangle admit light. The normal must
    /// be finite and within 0.0001 of unit length. Invalid or coplanar queries
    /// return zero. No visibility blockers other than the receiving horizon are
    /// included. Coordinates are subtracted before adding the opening extent.
    public func diffuseVisibility(at point: SIMD3<Float>, normal: SIMD3<Float>) -> Float {
        guard point.x.isFinite, point.y.isFinite, point.z.isFinite,
              normal.x.isFinite, normal.y.isFinite, normal.z.isFinite else { return 0 }
        let n0 = SIMD3<Double>(normal)
        let length = sqrt(simd_dot(n0, n0))
        guard abs(length - 1) <= 0.0001 else { return 0 }
        let n = n0 / length
        let relative = SIMD3<Double>(center) - SIMD3<Double>(point)
        let u = SIMD3<Double>(halfU), v = SIMD3<Double>(halfV)
        guard simd_dot(relative, simd_cross(u, v)) != 0 else { return 0 }

        var original = Polygon()
        original.append(relative - u - v)
        original.append(relative + u - v)
        original.append(relative + u + v)
        original.append(relative - u + v)

        // Exact clipping produces at most five vertices. Six slots also cover
        // every possible rounded corner-sign pattern without allocating.
        var visible = Polygon()
        var previous = original[3]
        var previousHeight = simd_dot(previous, n)
        for index in 0..<4 {
            let current = original[index]
            let height = simd_dot(current, n)
            if (height > 0) != (previousHeight > 0) {
                let fraction = previousHeight / (previousHeight - height)
                visible.append(previous + (current - previous) * fraction)
            }
            if height > 0 { visible.append(current) }
            previous = current
            previousHeight = height
        }
        guard visible.count >= 3 else { return 0 }

        var sum: Double = 0
        for index in 0..<visible.count {
            let a0 = visible[index], b0 = visible[(index + 1) % visible.count]
            let a = a0 / sqrt(simd_dot(a0, a0))
            let b = b0 / sqrt(simd_dot(b0, b0))
            let cross = simd_cross(a, b)
            let crossLength = sqrt(simd_dot(cross, cross))
            if crossLength > 0 {
                sum += atan2(crossLength, simd_dot(a, b)) * simd_dot(cross, n) / crossLength
            }
        }
        return Float(min(1, max(0, abs(sum) / (2 * Double.pi))))
    }

    private struct Polygon {
        private var a = SIMD3<Double>.zero, b = SIMD3<Double>.zero, c = SIMD3<Double>.zero
        private var d = SIMD3<Double>.zero, e = SIMD3<Double>.zero, f = SIMD3<Double>.zero
        private(set) var count = 0

        subscript(index: Int) -> SIMD3<Double> {
            switch index {
            case 0: a
            case 1: b
            case 2: c
            case 3: d
            case 4: e
            default: f
            }
        }

        mutating func append(_ point: SIMD3<Double>) {
            switch count {
            case 0: a = point
            case 1: b = point
            case 2: c = point
            case 3: d = point
            case 4: e = point
            case 5: f = point
            default: preconditionFailure("Four edges produce at most six clipped vertices")
            }
            count += 1
        }
    }
}
