import simd

/// Game-supplied landmarks in a common upright local frame, in metres.
/// The solver checks geometry, not a demographic or medical reference range.
public struct HumanContactResponse: Sendable {
    public struct Build: Sendable {
        public let thigh, shin, reach: Float
        public init?(hip: SIMD3<Float>, knee: SIMD3<Float>, ankle: SIMD3<Float>,
                     shoulder: SIMD3<Float>, wrist: SIMD3<Float>) {
            let a = simd_distance(hip, knee), b = simd_distance(knee, ankle)
            let arm = simd_distance(shoulder, wrist)
            guard [a,b,arm].allSatisfy({ $0.isFinite && (0.05...2).contains($0) }),
                  hip.y > knee.y, knee.y > ankle.y else { return nil }
            thigh = a
            shin = b
            reach = arm
        }
    }

    public struct Sample: Sendable {
        public let flexion, wrinkle, radialScale, supportMargin: Float
        public let correctStep: Bool
    }

    /// A length-preserving hinge and a constant-volume cylindrical
    /// approximation. Negative support margin requests a recovery step.
    public static func solve(_ build: Build, hipToAnkle: Float, lateralSpeed: Float,
                             supportHalfWidth: Float, centerOffset: Float) -> Sample? {
        let a = build.thigh, b = build.shin
        guard hipToAnkle > abs(a-b), hipToAnkle <= a+b, lateralSpeed.isFinite,
              centerOffset.isFinite, (0.001...2).contains(supportHalfWidth) else { return nil }
        let angle = acos(min(1, max(-1, (hipToAnkle * hipToAnkle - a*a - b*b) / (2*a*b))))
        let fold = min(1, angle / 2)
        let margin = supportHalfWidth - abs(centerOffset + lateralSpeed * sqrt(hipToAnkle / 9.81))
        guard margin.isFinite else { return nil }
        return Sample(flexion: angle, wrinkle: fold * fold * (3 - 2 * fold),
                      radialScale: 1 / sqrt(1 - 0.12 * fold), supportMargin: margin, correctStep: margin < 0)
    }

    /// Two phalanges flex around a cylindrical handle. Stop at first pad
    /// contact. Reject an unreachable cylinder instead of claiming a grasp.
    public static func curl(lengths: SIMD2<Float>, center: SIMD2<Float>,
                            radius: Float, maximumAngle: Float) -> Float? {
        guard (0.001...0.2).contains(lengths.x), (0.001...0.2).contains(lengths.y),
              (0.001...0.2).contains(radius), (0...1.6).contains(maximumAngle),
              center.x.isFinite, center.y.isFinite else { return nil }
        func touches(_ angle: Float) -> Bool {
            let tip = lengths.x * SIMD2(cos(angle), sin(angle))
                + lengths.y * SIMD2(cos(angle * 1.6), sin(angle * 1.6))
            return simd_distance(tip, center) <= radius
        }
        if touches(0) { return 0 }
        var low: Float = 0
        for step in 1...32 {
            var high = maximumAngle * Float(step) / 32
            if touches(high) {
                for _ in 0..<12 {
                    let mid = (low + high) / 2
                    if touches(mid) { high = mid } else { low = mid }
                }
                return high
            }
            low = high
        }
        return nil
    }
}
