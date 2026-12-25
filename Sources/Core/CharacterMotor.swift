import simd

extension SkeletalBody.SwingWindow {
    /// Y-up swing through a raised waypoint. Rise early before advancing
    /// onto a step and descend late when stepping down. Clearance is above
    /// the higher endpoint, not a guarantee against intervening geometry.
    public func footTarget(at elapsed: Double, from start: SIMD3<Float>, to end: SIMD3<Float>,
                           clearanceMetres: Float) -> SIMD3<Float>? {
        guard let t = phase(at: elapsed), clearanceMetres.isFinite, clearanceMetres >= 0,
              start.indices.allSatisfy({ start[$0].isFinite && end[$0].isFinite }) else { return nil }
        let apex = max(start.y, end.y) + clearanceMetres
        guard apex.isFinite else { return nil }
        if t == 0 { return start }
        if t == 1 { return end }
        func ease(_ u: Double) -> Double { u * u * (3 - 2 * u) }
        let delay: Double = end.y > start.y ? 0.20 : 0
        let lead: Double = end.y < start.y ? 0.20 : 0
        let weight = ease(min(1, max(0, (t - delay) / (1 - delay - lead))))
        var point = SIMD3<Double>(start) * (1 - weight) + SIMD3<Double>(end) * weight
        let peak = 0.5 - delay / 2 + lead / 2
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
