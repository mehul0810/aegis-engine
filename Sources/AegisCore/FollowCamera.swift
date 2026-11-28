import simd

/// Clips the horizontal follow-camera arm before it crosses scene geometry.
/// This is a conservative footprint test, not a height-aware camera system.
public enum FollowCamera {
    public static func clearDistance(from anchor: SIMD2<Float>, toward eye: SIMD2<Float>,
                                     blockers: [Bounds], padding: Float = 0.15) -> Float {
        let delta = eye - anchor
        let length = simd_length(delta)
        guard length.isFinite, length > 0, padding.isFinite, padding >= 0 else { return 0 }
        var fraction: Float = 1
        let clearance = SIMD2<Float>(repeating: padding)
        for box in blockers {
            var enter: Float = 0
            var leave = fraction
            var intersects = true
            for axis in 0..<2 {
                let lower = box.lower[axis] - clearance[axis]
                let upper = box.upper[axis] + clearance[axis]
                if delta[axis] == 0 {
                    if anchor[axis] < lower || anchor[axis] > upper {
                        intersects = false
                        break
                    }
                } else {
                    let a = (lower - anchor[axis]) / delta[axis]
                    let b = (upper - anchor[axis]) / delta[axis]
                    enter = max(enter, min(a, b))
                    leave = min(leave, max(a, b))
                    if enter > leave {
                        intersects = false
                        break
                    }
                }
            }
            if intersects { fraction = enter }
        }
        return fraction * length
    }
}
