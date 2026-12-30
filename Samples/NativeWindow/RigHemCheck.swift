import AegisCore
import AegisMetal
import simd

/// Check both waist bands against the upper trousers on the two-actor take.
/// This supplements the sparse cage. It tests transverse triangle crossings
/// at sampled poses, not coplanar contact, clearance or continuous time.
enum RigHemCheck {
    typealias V = SIMD3<Double>

    private struct Triangle {
        let a, b, c, low, high: V

        init(_ a: V, _ b: V, _ c: V) {
            self.a = a
            self.b = b
            self.c = c
            low = simd_min(a,simd_min(b,c))
            high = simd_max(a,simd_max(b,c))
        }

        func touches(_ p: V, _ q: V) -> Bool {
            let direction = q-p, ab = b-a, ac = c-a
            let h = simd_cross(direction,ac), determinant = simd_dot(ab,h)
            guard abs(determinant) > 1e-14 else { return false }
            let u = simd_dot(p-a,h)/determinant
            if !(0...1).contains(u) { return false }
            let k = simd_cross(p-a,ab)
            let v = simd_dot(direction,k)/determinant
            return v >= 0 && u+v <= 1 && (0...1).contains(simd_dot(ac,k)/determinant)
        }

        func crosses(_ t: Self) -> Bool {
            guard simd_reduce_min(high-t.low) >= 0, simd_reduce_min(t.high-low) >= 0 else { return false }
            return touches(t.a,t.b) || touches(t.b,t.c) || touches(t.c,t.a)
                || t.touches(a,b) || t.touches(b,c) || t.touches(c,a)
        }
    }

    static func validate(_ cut: SkinBinding, pose: Skeleton.Pose) throws {
        let mesh = cut.mesh
        let legs = mesh.submeshes.filter { $0.material.rawValue == 1 && $0.indexRange.count == 9*14*6 }
        guard let palette = cut.palette(for: pose), legs.count == 2,
              let band = mesh.submeshes.last, band.material.rawValue == 0, band.indexRange.count == 96
        else { throw RenderError.resources }
        var points = [Int:V]()
        func point(_ offset: Int) throws -> V {
            let i = Int(mesh.indices[offset])
            if let p = points[i] { return p }
            let p = try RigMeasurements.referencePoint(mesh.vertices[i].position, row: cut.influences[i],
                                                        palette: palette, volume: true)
            let v = V(Double(p.x),Double(p.y),Double(p.z))
            points[i] = v
            return v
        }
        func triangles(_ range: Range<Int>) throws -> [Triangle] {
            try stride(from: range.lowerBound,to: range.upperBound,by: 3).map { index in
                try Triangle(point(index),point(index+1),point(index+2))
            }
        }
        let hem = try triangles(band.indexRange) + triangles(0..<96)
        for leg in legs {
            let end = leg.indexRange.upperBound
            let thigh = try triangles((end-4*14*6)..<end)
            for (k,t) in hem.enumerated() {
                if let hit = thigh.firstIndex(where: t.crosses) {
                    throw RenderError.badCommand("Jacket triangle \(k) crossed upper trouser triangle \(hit)")
                }
            }
        }
    }
}
