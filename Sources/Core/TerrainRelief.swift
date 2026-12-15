import simd

/// Stateless local-metre terrain modifiers. Sample both sides of a tile edge
/// using the same coordinates, seed and spacing, including the normal halo.
public struct TerrainRelief: Sendable {
    private let seed: UInt32
    private let wavelength: Float
    private let octaves: Int

    public init?(seed: UInt32, wavelength: Float, octaves: Int) {
        guard wavelength.isFinite, wavelength > 0, (1...6).contains(octaves) else { return nil }
        self.seed = seed
        self.wavelength = wavelength
        self.octaves = octaves
    }

    /// Smooth value noise with halving amplitude. Reject coordinates beyond
    /// the local lattice precision budget before integer conversion.
    public func sample(_ point: SIMD2<Float>) -> Float? {
        var uv = point / wavelength
        var sum: Float = 0, weight: Float = 1, total: Float = 0
        for level in 0..<octaves {
            guard abs(uv.x) < 1_048_576, abs(uv.y) < 1_048_576 else { return nil }
            let x = Int32(uv.x.rounded(.down)), y = Int32(uv.y.rounded(.down))
            func value(_ i: Int32, _ j: Int32) -> Float {
                var h = seed ^ (UInt32(bitPattern: i) &* 0x9e3779b1)
                h = (h ^ (h >> 16)) &* 0x846ca68b
                h ^= (UInt32(bitPattern: j) &* 0x85ebca77) ^ (UInt32(level) &* 0xc2b2ae3d)
                h = (h ^ (h >> 16)) &* 0x7feb352d
                h = (h ^ (h >> 15)) &* 0x846ca68b
                return Float((h ^ (h >> 16)) >> 8) / 8_388_608 - 1
            }
            let f = uv - SIMD2(Float(x), Float(y))
            let t = f * f * (3 - 2 * f)
            let a = value(x,y) * (1-t.x) + value(x+1,y) * t.x
            let b = value(x,y+1) * (1-t.x) + value(x+1,y+1) * t.x
            sum += (a * (1-t.y) + b * t.y) * weight
            total += weight
            weight *= 0.5
            uv *= 2
        }
        return min(1, max(-1, sum / total))
    }

    /// A compact elliptical rise or depression with zero slope at its rim.
    public struct Mound: Sendable {
        private let center, radii: SIMD2<Float>
        private let height: Float

        public init?(center: SIMD2<Float>, radii: SIMD2<Float>, height: Float) {
            guard center.x.isFinite, center.y.isFinite, height.isFinite,
                  radii.x.isFinite, radii.y.isFinite, radii.x > 0, radii.y > 0 else { return nil }
            self.center = center
            self.radii = radii
            self.height = height
        }

        public func offset(at point: SIMD2<Float>) -> Float? {
            guard point.x.isFinite, point.y.isFinite else { return nil }
            let delta = (point - center) / radii
            guard abs(delta.x) < 1, abs(delta.y) < 1 else { return 0 }
            let t = max(0, 1 - simd_length_squared(delta))
            return height * t * t
        }
    }
}
