import simd

extension SkeletalBody {
    /// A single step interval with time reserved for support before takeoff
    /// and after landing. All three times use the caller's same time unit.
    public struct SwingWindow: Sendable {
        public let duration: Double
        public let liftOff: Double
        public let touchdown: Double

        public init?(duration: Double, liftOff: Double, touchdown: Double) {
            guard duration.isFinite, liftOff >= 0, liftOff < touchdown, touchdown <= duration else { return nil }
            self.duration = duration
            self.liftOff = liftOff
            self.touchdown = touchdown
        }

        /// Amplitude multiplier for a fixed displacement profile compressed
        /// from the entire step into its airborne interval. Two derivatives
        /// in time cancel this squared time ratio at corresponding phases.
        /// This does not bound acceleration of a moving target or refitted pose.
        public var accelerationPreservingScale: Double {
            let ratio = (touchdown - liftOff) / duration
            return ratio * ratio
        }

        /// Intersect the swing with the opposite foot's stance. Flight and
        /// double support contribute no lateral correction. Apply before IK.
        public func lateralTransfer(at elapsed: Double, stanceStart: Double, stanceEnd: Double,
                                    lateralDistanceMetres distance: Double, maximumMetres limit: Double) -> Double? {
            guard elapsed.isFinite, stanceStart >= 0, stanceStart < stanceEnd, stanceEnd <= duration,
                  distance.isFinite, limit.isFinite, limit >= 0 else { return nil }
            let start = max(liftOff, stanceStart), end = min(touchdown, stanceEnd)
            guard elapsed > start, elapsed < end, limit > 0 else { return 0 }
            let phase = (elapsed - start) / (end - start)
            let pulse = 4 * phase * (1 - phase)
            return min(limit, max(-limit, distance)) * (pulse * pulse)
        }

        /// Clamp before and after the step for continuous trajectory sampling.
        /// Only the open interval between 0 and 1 is airborne.
        public func phase(at elapsed: Double) -> Double? {
            guard elapsed.isFinite else { return nil }
            if elapsed <= liftOff { return 0 }
            if elapsed >= touchdown { return 1 }
            // Roundoff in subtraction or division must not create contact
            // inside the open interval.
            let value = (elapsed - liftOff) / (touchdown - liftOff)
            return min(Double(1).nextDown, max(Double.leastNonzeroMagnitude, value))
        }
    }
}

extension SkeletalBody.Sample {
    /// Horizontal pelvis displacement toward a stance target in this sample's
    /// Y-up metre frame. Apply in the parent's frame, then refit contacts.
    /// The swing envelope has zero slope at both handoffs. Smooth saturation
    /// limits the displacement without snapping at a distance threshold.
    public func weightShift(toward target: SIMD3<Float>, swingPhase: Float,
                            maximumMetres: Float) -> SIMD3<Float>? {
        guard target.x.isFinite, target.y.isFinite, target.z.isFinite,
              (0...1).contains(swingPhase), maximumMetres.isFinite, maximumMetres >= 0 else { return nil }
        guard maximumMetres > 0, swingPhase > 0, swingPhase < 1 else { return .zero }
        var offset = SIMD3<Double>(target) - centerOfMass
        offset.y = 0
        let limit = Double(maximumMetres), t = Double(swingPhase)
        let pulse = 4 * t * (1 - t)
        let scale = limit / (simd_length_squared(offset) + limit * limit).squareRoot()
        return SIMD3<Float>(offset * (scale * pulse * pulse))
    }

    /// Supplemental shift when a clip already supplies lateral translation.
    /// The authored offset is relative to the neutral pelvis, in the same
    /// frame as the target. Credit only travel along the requested direction.
    /// Never reverse the request or amplify it to fight opposing motion.
    public func weightShift(toward target: SIMD3<Float>, swingPhase: Float,
                            maximumMetres: Float, authoredOffset: SIMD3<Float>) -> SIMD3<Float>? {
        guard authoredOffset.x.isFinite, authoredOffset.y.isFinite, authoredOffset.z.isFinite,
              let requested = weightShift(toward: target, swingPhase: swingPhase, maximumMetres: maximumMetres)
        else { return nil }
        let displacement = SIMD3<Double>(requested)
        let squared = simd_length_squared(displacement)
        guard squared > 0 else { return .zero }
        let credit = simd_dot(SIMD3<Double>(authoredOffset), displacement) / squared
        return SIMD3<Float>(displacement * (1 - min(1, max(0, credit))))
    }

    /// Signed distance in metres from the projected centre of mass to the
    /// convex hull of the active contacts. Positive inside, negative outside.
    /// Contacts must share this sample's Y-up, local metre frame. Supply
    /// 3...64 points spanning an area. This does not model dynamics or friction.
    public func supportMargin(contacts: [SIMD3<Float>]) -> Double? {
        guard let hull = Self.supportHull(contacts) else { return nil }
        return Self.margin(at: [centerOfMass.x, centerOfMass.z], hull: hull)
    }

    public struct SupportMargins: Sendable {
        public let projected: Double
        public let extrapolated: Double
    }

    /// Signed margins in metres for the current centre and the inverted
    /// pendulum estimate x + v * sqrt(l/g). Supply horizontal XZ velocity
    /// relative to the support surface, in the same frame as the contacts.
    /// A negative value alone does not predict a fall or require a correction.
    public func supportMargins(contacts: [SIMD3<Float>], velocityXZMetresPerSecond velocity: SIMD2<Float>,
                               legLengthMetres length: Float, gravityMetresPerSecondSquared gravity: Float)
        -> SupportMargins? {
        guard velocity.x.isFinite, velocity.y.isFinite, length.isFinite, length > 0,
              gravity.isFinite, gravity > 0, let hull = Self.supportHull(contacts) else { return nil }
        let center = SIMD2(centerOfMass.x, centerOfMass.z)
        let estimate = center + SIMD2<Double>(velocity) * (Double(length) / Double(gravity)).squareRoot()
        return SupportMargins(projected: Self.margin(at: center, hull: hull),
                              extrapolated: Self.margin(at: estimate, hull: hull))
    }

    private typealias Point = SIMD2<Double>

    private static func cross(_ a: Point, _ b: Point) -> Double { a.x * b.y - a.y * b.x }

    private static func supportHull(_ contacts: [SIMD3<Float>]) -> [Point]? {
        guard (3...64).contains(contacts.count),
              contacts.allSatisfy({ $0.x.isFinite && $0.y.isFinite && $0.z.isFinite }) else { return nil }
        let points = contacts.map { Point(Double($0.x), Double($0.z)) }.sorted {
            $0.x == $1.x ? $0.y < $1.y : $0.x < $1.x
        }

        // Monotone chain. Discard duplicate points and interior collinear
        // samples so every surviving edge has nonzero length.
        var hull = [Point]()
        hull.reserveCapacity(points.count + 1)
        func append(_ point: Point, start: Int) {
            if hull.last == point { return }
            while hull.count >= start + 2 {
                let a = hull[hull.count - 2], b = hull[hull.count - 1]
                if cross(b - a, point - b) > 0 { break }
                hull.removeLast()
            }
            hull.append(point)
        }
        for point in points { append(point, start: 0) }
        let last = hull.count - 1
        for point in points.reversed() { append(point, start: last) }
        // The closing vertex repeats the first.
        guard hull.count >= 4 else { return nil }
        return hull
    }

    private static func margin(at center: Point, hull: [Point]) -> Double {
        var inside = true
        var squared = Double.infinity
        for i in 1..<hull.count {
            let edge = hull[i] - hull[i - 1]
            let fromStart = center - hull[i - 1], fromEnd = center - hull[i]
            // Use the nearer endpoint to avoid subtracting two long, almost
            // equal vectors when the centre is just beyond a distant edge.
            let a = simd_length_squared(fromStart), b = simd_length_squared(fromEnd)
            let area = cross(edge, a <= b ? fromStart : fromEnd)
            if area < 0 { inside = false }
            if simd_dot(fromStart, edge) <= 0 || simd_dot(fromEnd, edge) >= 0 {
                squared = min(squared, a, b)
            } else {
                squared = min(squared, area * area / simd_length_squared(edge))
            }
        }
        let distance = squared.squareRoot()
        return inside ? distance : -distance
    }
}
