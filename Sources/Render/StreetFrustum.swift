import simd

// Internal, conservative reference for Metal clip space: -w...w in X/Y and
// 0...w in Z. Reverse-Z changes the projection, not these inequalities.
struct StreetVisibilityBounds {
    let center: SIMD3<Float>
    let halfExtent: SIMD3<Float>
}

struct StreetFrustum {
    private struct Plane {
        let normal: SIMD3<Double>
        let offset: Double

        init?(_ value: SIMD4<Double>) {
            guard value.x.isFinite, value.y.isFinite, value.z.isFinite, value.w.isFinite,
                  abs(value.x) + abs(value.y) + abs(value.z) > 1e-14 else { return nil }
            normal = SIMD3(value.x, value.y, value.z)
            offset = value.w
        }

        func excludes(center: SIMD3<Double>, halfExtent: SIMD3<Double>) -> Bool {
            let distance = simd_dot(normal, center) + offset
            let radius = simd_dot(simd_abs(normal), halfExtent)
            // Keep borderline boxes: CPU and GPU evaluate transformations with
            // different rounding. Never reject on a non-finite intermediate.
            let magnitude = simd_dot(simd_abs(normal), simd_abs(center) + halfExtent) + abs(offset) + 1
            let tolerance = 1e-5 * magnitude
            guard distance.isFinite, radius.isFinite, tolerance.isFinite else { return false }
            return distance + radius < -tolerance
        }
    }

    private let left: Plane, right: Plane, bottom: Plane, top: Plane, near: Plane, far: Plane

    init?(worldToClip matrix: simd_float4x4) {
        func row(_ i: Int) -> SIMD4<Double> {
            SIMD4(Double(matrix[0][i]), Double(matrix[1][i]), Double(matrix[2][i]), Double(matrix[3][i]))
        }
        let x = row(0), y = row(1), z = row(2), w = row(3)
        guard let left = Plane(w + x), let right = Plane(w - x),
              let bottom = Plane(w + y), let top = Plane(w - y),
              let near = Plane(z), let far = Plane(w - z) else { return nil }
        self.left = left; self.right = right; self.bottom = bottom
        self.top = top; self.near = near; self.far = far
    }

    /// False means definitely outside. Invalid bounds are deliberately visible.
    func mayIntersect(_ bounds: StreetVisibilityBounds) -> Bool {
        let c = bounds.center, h = bounds.halfExtent
        guard c.x.isFinite, c.y.isFinite, c.z.isFinite,
              h.x.isFinite, h.y.isFinite, h.z.isFinite,
              h.x >= 0, h.y >= 0, h.z >= 0 else { return true }
        let center = SIMD3(Double(c.x), Double(c.y), Double(c.z))
        let half = SIMD3(Double(h.x), Double(h.y), Double(h.z))
        return !left.excludes(center: center, halfExtent: half)
            && !right.excludes(center: center, halfExtent: half)
            && !bottom.excludes(center: center, halfExtent: half)
            && !top.excludes(center: center, halfExtent: half)
            && !near.excludes(center: center, halfExtent: half)
            && !far.excludes(center: center, halfExtent: half)
    }
}

// Emit ordered runs without allocating a compacted per-frame instance array.
func forEachStreetVisibleRun(_ bounds: [StreetVisibilityBounds], frustum: StreetFrustum?,
                             _ emit: (Range<Int>) -> Void) -> (submitted: Int, drawCalls: Int) {
    var first: Int?, submitted = 0, draws = 0
    for i in 0...bounds.count {
        let visible = i < bounds.count && (frustum?.mayIntersect(bounds[i]) ?? true)
        if visible && first == nil { first = i }
        if !visible, let start = first {
            emit(start..<i)
            submitted += i - start; draws += 1; first = nil
        }
    }
    return (submitted, draws)
}

// Bound the number of draws. When full, combine the pair with the
// smallest gap; retaining those extra casters is conservative.
func collectStreetShadowRuns(_ bounds: [StreetVisibilityBounds], frustum: StreetFrustum?,
                             limit: Int, runs: inout [Range<Int>]) -> Bool {
    runs.removeAll(keepingCapacity: true)
    guard let frustum, limit > 0 else { return false }
    _ = forEachStreetVisibleRun(bounds, frustum: frustum) { range in
        if runs.count < limit {
            runs.append(range)
            return
        }
        let last = runs.count - 1
        var merge = last
        var gap = range.lowerBound - runs[last].upperBound
        for index in 0..<last {
            let candidate = runs[index + 1].lowerBound - runs[index].upperBound
            if candidate < gap {
                merge = index
                gap = candidate
            }
        }
        if merge == last {
            runs[last] = runs[last].lowerBound..<range.upperBound
        } else {
            let end = runs.remove(at: merge + 1).upperBound
            runs[merge] = runs[merge].lowerBound..<end
            runs.append(range)
        }
    }
    return true
}
