import simd

/// A rectangular paint mark on a flat, uniformly colored receiver. All lengths
/// are in receiver-local metres. The caller owns the mark count, depth offset,
/// receiver transform and lifetime of any rendered mesh.
public struct PlanarSurfaceMark: Sendable {
    public struct Placement: Equatable, Sendable {
        public let center: SIMD2<Float>
        public let size: SIMD2<Float>
        public let linearColor: SIMD3<Float>
    }

    private let minimum: SIMD2<Float>
    private let maximum: SIMD2<Float>
    private let color: SIMD3<Float>
    private let opacity: Float
    private let lifetime: Range<UInt64>

    public init?(minimum: SIMD2<Float>, maximum: SIMD2<Float>, linearColor: SIMD3<Float>,
                 opacity: Float, lifetime: Range<UInt64>) {
        guard !lifetime.isEmpty, (0...1).contains(opacity),
              (0..<2).allSatisfy({ minimum[$0].isFinite && maximum[$0].isFinite && minimum[$0] < maximum[$0] }),
              (0..<3).allSatisfy({ (0...1).contains(linearColor[$0]) }) else { return nil }
        self.minimum = minimum
        self.maximum = maximum
        self.color = linearColor
        self.opacity = opacity
        self.lifetime = lifetime
    }

    /// Clip against the centered receiver and mix linear albedo before lighting.
    /// Expired, fully clipped or invalid marks submit no geometry.
    public func placement(at tick: UInt64, receiverSize: SIMD2<Float>,
                          linearAlbedo: SIMD3<Float>) -> Placement? {
        placement(at: tick, offset: .zero, receiverSize: receiverSize, linearAlbedo: linearAlbedo)
    }

    /// A caller can replay an independently moving mark by supplying its
    /// absolute displacement from the authored rectangle, in local metres.
    /// Translation precedes clipping, so previously clipped edges may reappear.
    public func placement(at tick: UInt64, offset: SIMD2<Float>, receiverSize: SIMD2<Float>,
                          linearAlbedo: SIMD3<Float>) -> Placement? {
        guard lifetime.contains(tick), opacity > 0,
              (0..<2).allSatisfy({ receiverSize[$0].isFinite && receiverSize[$0] > 0 }),
              (0..<3).allSatisfy({ (0...1).contains(linearAlbedo[$0]) }) else { return nil }
        let half = receiverSize * 0.5
        let first = minimum + offset, last = maximum + offset
        guard first.x.isFinite, first.y.isFinite, last.x.isFinite, last.y.isFinite else { return nil }
        let lower = simd_max(first, -half)
        let size = simd_min(last, half) - lower
        guard size.x > 0, size.y > 0 else { return nil }
        return Placement(center: lower + size * 0.5, size: size,
                         linearColor: linearAlbedo * (1 - opacity) + color * opacity)
    }
}
