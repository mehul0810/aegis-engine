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

extension WorldPosition {
    /// Explicit shared local conversion and Float quantization budget. This
    /// measures error relative to represented Double coordinates, not lost
    /// precision in a consumer's original authored world position.
    public struct LocalFrame: Equatable, Sendable {
        public let origin: WorldPosition
        public let maximumAxisOffsetMeters: Double
        public let maximumQuantizationErrorMeters: Double

        public init?(origin: WorldPosition, maximumAxisOffsetMeters: Double,
                     maximumQuantizationErrorMeters: Double) {
            guard maximumAxisOffsetMeters.isFinite, maximumAxisOffsetMeters > 0,
                  maximumAxisOffsetMeters <= Double(Float.greatestFiniteMagnitude),
                  maximumQuantizationErrorMeters.isFinite, maximumQuantizationErrorMeters >= 0
            else { return nil }
            self.origin = origin
            self.maximumAxisOffsetMeters = maximumAxisOffsetMeters
            self.maximumQuantizationErrorMeters = maximumQuantizationErrorMeters
        }

        public func localPosition(of point: WorldPosition) -> SIMD3<Float>? {
            convert(point.meters - origin.meters)
        }

        /// Publish a local simulation position into the shared absolute frame.
        /// Adding a small offset to a large Double origin can silently erase
        /// precision even when the Float itself is exact. Reject an absolute
        /// result outside the same per-axis error and range budgets instead.
        /// For origins where local detail cannot be represented absolutely,
        /// retain local state and use rebase(_:from:) directly.
        public func worldPosition(of local: SIMD3<Float>) -> WorldPosition? {
            let expected = SIMD3<Double>(local)
            guard convert(expected) != nil,
                  let point = origin.offset(by: expected) else { return nil }
            let actual = point.meters - origin.meters
            let error = actual - expected
            guard abs(error.x) <= maximumQuantizationErrorMeters,
                  abs(error.y) <= maximumQuantizationErrorMeters,
                  abs(error.z) <= maximumQuantizationErrorMeters,
                  let reconstructed = convert(actual) else { return nil }
            // Bound the complete Float -> Double -> Float round trip as well.
            let roundTrip = SIMD3<Double>(reconstructed) - expected
            guard abs(roundTrip.x) <= maximumQuantizationErrorMeters,
                  abs(roundTrip.y) <= maximumQuantizationErrorMeters,
                  abs(roundTrip.z) <= maximumQuantizationErrorMeters else { return nil }
            return point
        }

        /// Shift an existing local point directly into this frame without
        /// constructing an intermediate absolute coordinate (which may round
        /// away local detail). Fail before publishing either subsystem's state.
        public func rebase(_ point: SIMD3<Float>, from oldFrame: Self) -> SIMD3<Float>? {
            let previous = SIMD3<Double>(point)
            guard oldFrame.convert(previous) != nil else { return nil }
            return convert((oldFrame.origin.meters - origin.meters) + previous)
        }

        private func convert(_ value: SIMD3<Double>) -> SIMD3<Float>? {
            guard abs(value.x) <= maximumAxisOffsetMeters, abs(value.y) <= maximumAxisOffsetMeters,
                  abs(value.z) <= maximumAxisOffsetMeters else { return nil }
            let local = SIMD3<Float>(value)
            let error = SIMD3<Double>(local) - value
            guard abs(error.x) <= maximumQuantizationErrorMeters, abs(error.y) <= maximumQuantizationErrorMeters,
                  abs(error.z) <= maximumQuantizationErrorMeters else { return nil }
            return local
        }
    }
}
