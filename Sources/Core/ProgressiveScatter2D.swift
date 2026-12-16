/// Deterministic positions in a local unit square, independent of sector load order.
/// Use the same seed for one patch at every detail level. Retaining the first N
/// points preserves positions as detail changes. The caller bounds N, transforms
/// points to the surface and owns footprint clearance and obstacle tests.
public struct ProgressiveScatter2D: Sendable {
    private let shift: SIMD2<UInt32>

    public init(seed: UInt64) {
        // Mix adjacent patch IDs before translating the sequence on the unit torus.
        var value = seed &+ 0x9e3779b97f4a7c15
        value = (value ^ (value >> 30)) &* 0xbf58476d1ce4e5b9
        value = (value ^ (value >> 27)) &* 0x94d049bb133111eb
        value ^= value >> 31
        shift = [UInt32(truncatingIfNeeded: value), UInt32(value >> 32)]
    }

    /// One R2 sample in [0, 1) per axis, with constant work and no allocation.
    public func point(at index: UInt32) -> SIMD2<Float> {
        // Fixed-point steps 1/g and 1/g², where g³ = g + 1. Keep only 24 bits
        // so the upper edge never rounds to one in single precision.
        let x = shift.x &+ (index &* 0xc13fa9a9)
        let y = shift.y &+ (index &* 0x91e10da5)
        return SIMD2(Float(x >> 8), Float(y >> 8)) * 0x1p-24
    }
}
