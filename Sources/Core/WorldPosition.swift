/// An absolute world-space point in metres using double precision.
///
/// The engine does not assign a map-size limit. Games choose their world extent and convert
/// positions into bounded local coordinates relative to a nearby origin for simulation or GPU work.
public struct WorldPosition: Equatable, Sendable {
    public let meters: SIMD3<Double>

    public init?(meters: SIMD3<Double>) {
        guard Self.isFinite(meters) else { return nil }
        self.meters = meters
    }

    /// Returns a position offset in world space, or nil if the result is not representable.
    public func offset(by meters: SIMD3<Double>) -> Self? {
        guard Self.isFinite(meters) else { return nil }
        return Self(meters: self.meters + meters)
    }

    /// Converts this point to local Float coordinates relative to `origin`.
    ///
    /// `maximumAxisOffsetMeters` is selected by the calling game for its current local frame;
    /// it is not a limit on the game's absolute world extent.
    public func relative(to origin: Self, maximumAxisOffsetMeters: Double) -> SIMD3<Float>? {
        guard maximumAxisOffsetMeters.isFinite,
              maximumAxisOffsetMeters > 0,
              maximumAxisOffsetMeters <= Double(Float.greatestFiniteMagnitude)
        else { return nil }

        let delta = meters - origin.meters
        guard Self.isFinite(delta),
              abs(delta.x) <= maximumAxisOffsetMeters,
              abs(delta.y) <= maximumAxisOffsetMeters,
              abs(delta.z) <= maximumAxisOffsetMeters
        else { return nil }

        let local = SIMD3<Float>(Float(delta.x), Float(delta.y), Float(delta.z))
        guard Self.isFinite(local) else { return nil }
        return local
    }

    private static func isFinite(_ value: SIMD3<Double>) -> Bool {
        value.x.isFinite && value.y.isFinite && value.z.isFinite
    }

    private static func isFinite(_ value: SIMD3<Float>) -> Bool {
        value.x.isFinite && value.y.isFinite && value.z.isFinite
    }
}
