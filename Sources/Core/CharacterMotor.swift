import simd

extension SkeletalBody.SwingWindow {
    /// Fractions of the airborne interval, from lift-off to touchdown.
    /// Retiming leaves the endpoints and the support schedule unchanged.
    public struct StepTiming: Sendable {
        public let ascentApexPhase: Double
        public let travelDelay: Double

        /// Reserve at least a quarter of the swing on either side of the
        /// apex and 60% for horizontal travel. Begin advancing before the apex.
        public init?(ascentApexPhase: Double, travelDelay: Double) {
            guard (0.25...0.75).contains(ascentApexPhase), (0...0.4).contains(travelDelay),
                  travelDelay < ascentApexPhase else { return nil }
            self.ascentApexPhase = ascentApexPhase
            self.travelDelay = travelDelay
        }

        public static let standard = StepTiming(ascentApexPhase: 0.4, travelDelay: 0.2)!

        /// Local X rotation for an uphill ankle (+Y up, +Z forward).
        /// Supply the airborne phase from SwingWindow.phase(at:) or its
        /// complement when retracing the same step. Toe lift occupies the
        /// second half of the rise and toe dip the descent. Both return to
        /// level with zero angular speed. This does not test shoe clearance.
        public func footPitch(atPhase phase: Double, toeLiftRadians: Float,
                              toeDipRadians: Float) -> Float? {
            let range = Float(0)...(Float.pi / 6)
            guard (0...1).contains(phase), range.contains(toeLiftRadians),
                  range.contains(toeDipRadians) else { return nil }
            let rising = phase <= ascentApexPhase
            let t = rising ? 2 * phase / ascentApexPhase - 1
                           : (phase - ascentApexPhase) / (1 - ascentApexPhase)
            guard t > 0, t < 1 else { return 0 }
            let pulse = Float(4 * t * (1 - t))
            return (rising ? -toeLiftRadians : toeDipRadians) * pulse * pulse
        }
    }

    /// Y-up swing through a raised waypoint. Rise early before advancing
    /// onto a step and descend late when stepping down. Clearance is above
    /// the higher endpoint, not a guarantee against intervening geometry.
    public func footTarget(at elapsed: Double, from start: SIMD3<Float>, to end: SIMD3<Float>,
                           clearanceMetres: Float) -> SIMD3<Float>? {
        footTarget(at: elapsed, from: start, to: end, clearanceMetres: clearanceMetres, timing: .standard)
    }

    /// Use the supplied timing uphill and its time reverse downhill. Level
    /// strides always travel for the full swing and peak halfway through.
    /// Fit to the rig and check the whole shoe against the step after IK.
    public func footTarget(at elapsed: Double, from start: SIMD3<Float>, to end: SIMD3<Float>,
                           clearanceMetres: Float, timing: StepTiming) -> SIMD3<Float>? {
        guard let t = phase(at: elapsed), clearanceMetres.isFinite, clearanceMetres >= 0,
              start.indices.allSatisfy({ start[$0].isFinite && end[$0].isFinite }) else { return nil }
        let apex = max(start.y, end.y) + clearanceMetres
        guard apex.isFinite else { return nil }
        if t == 0 { return start }
        if t == 1 { return end }
        func ease(_ u: Double) -> Double { u * u * (3 - 2 * u) }
        let delay = end.y > start.y ? timing.travelDelay : 0
        let lead = end.y < start.y ? timing.travelDelay : 0
        let weight = ease(min(1, max(0, (t - delay) / (1 - delay - lead))))
        var point = SIMD3<Double>(start) * (1 - weight) + SIMD3<Double>(end) * weight
        let peak: Double
        if end.y > start.y { peak = timing.ascentApexPhase }
        else if end.y < start.y { peak = 1 - timing.ascentApexPhase }
        else { peak = 0.5 }
        let rise = t <= peak ? ease(t / peak) : ease((1 - t) / (1 - peak))
        let base = t <= peak ? start.y : end.y
        point.y = Double(base) * (1 - rise) + Double(apex) * rise
        return SIMD3<Float>(point)
    }
}

extension Skeleton {
    /// Smallest downward translation needed to bring an ankle within
    /// its chain's outer reach, in skeleton units. Use the largest result for both legs,
    /// then refit and verify contacts (including minimum reach and limits).
    /// Reject unsupported targets above the hip or beyond lateral reach.
    public func requiredDrop(for pose: Pose, tip: Int, target: SIMD3<Float>,
                             reserve: Float) -> Float? {
        guard reserve.isFinite, reserve >= 0,
              joints.indices.contains(tip), let knee = joints[tip].parentIndex,
              let hip = joints[knee].parentIndex, let globals = globalMatrices(for: pose),
              pose.locals.allSatisfy({ $0.scale == SIMD3(repeating: 1) }),
              target.indices.allSatisfy({ target[$0].isFinite }) else { return nil }
        let reach = simd_length(SIMD3<Double>(pose.locals[tip].translation))
            + simd_length(SIMD3<Double>(pose.locals[knee].translation)) - Double(reserve)
        let origin = globals[hip].columns.3
        let delta = SIMD3<Double>(SIMD3<Float>(origin.x, origin.y, origin.z)) - SIMD3<Double>(target)
        let remaining = reach * reach - delta.x * delta.x - delta.z * delta.z
        guard reach > 0, delta.y >= 0, remaining >= 0 else { return nil }
        let drop = Float(max(0, delta.y - remaining.squareRoot()))
        return drop.isFinite ? drop : nil
    }
}
