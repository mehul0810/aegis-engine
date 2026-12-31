import AegisCore
import AegisMetal
import simd

/// Rig-specific binding. Neither anatomical offsets nor this silent take
/// belong to the reusable performance sampler.
enum RigExpression: Int, CaseIterable {
    case gaze = 16, lid, brow, lower, upper, corner

    static func take(phonemes: Bool, seal: Bool) throws -> FacialPerformance {
        let expressions: [FacialPerformance.Expression] = [
            .init(tick: 0), .init(tick: 30, gaze: [-0.68,0.4]),
            .init(tick: 58, gaze: [0,-0.36]), .init(tick: 80),
            .init(tick: 84, blink: 1), .init(tick: 86, blink: 1), .init(tick: 93),
            .init(tick: 185, gaze: [0.28,-0.25]), .init(tick: 227),
            .init(tick: 248, gaze: [0.87,0.2], brow: 0.24), .init(tick: 308),
            .init(tick: 322, gaze: [0.25,-0.2], smile: 0.8, brow: 0.5),
            .init(tick: 342, gaze: [0.25,-0.2], smile: 0.8, brow: 0.5),
            .init(tick: 346, blink: 1, smile: 0.8, brow: 0.5),
            .init(tick: 352, smile: 0.8, brow: 0.5),
            .init(tick: 390, gaze: [0.1,-0.7], smile: 0.8, brow: 0.25),
            .init(tick: 420, gaze: [0.2,-0.3], smile: 0.35),
            .init(tick: 447), .init(tick: 480)
        ]
        // Authored lip closures and vowel peaks /m a m u a m/ at 60 Hz.
        let speech: [FacialPerformance.Viseme] = seal ? [
            .init(tick: 319), .init(tick: 324, jaw: 0, round: 0, lips: .init(press: 1)), .init(tick: 334, jaw: 1),
            .init(tick: 341, jaw: 0, round: 0, lips: .init(press: 1)), .init(tick: 351, jaw: 0.38, round: 1),
            .init(tick: 365, jaw: 0.93), .init(tick: 377, jaw: 0, round: 0, lips: .init(press: 1)), .init(tick: 382)
        ] : [
            .init(tick: 324), .init(tick: 334, jaw: 1), .init(tick: 341),
            .init(tick: 351, jaw: 0.38, round: 1), .init(tick: 365, jaw: 0.93), .init(tick: 377)
        ]
        guard let take = FacialPerformance(expressions: expressions, visemes: phonemes ? speech : [], maximumKeys: 64)
        else { throw RenderError.resources }
        return take
    }

    static func apply(_ sample: FacialPerformance.Sample, cue: SIMD3<Float>?, to locals: inout [Skeleton.Transform]) throws {
        let press = (sample.lips?.press ?? 0)*0.0001
        let aim = cue ?? SIMD3(sample.gaze, sample.brow)
        for joint in allCases {
            let delta: SIMD3<Float>
            switch joint {
            case .gaze: delta = [aim.x*0.003, aim.y*0.0015, 0]
            case .lid: delta = [0, -sample.blink*0.0125, 0]
            case .brow: delta = [0, aim.z*0.006, 0]
            case .lower: delta = [0, -sample.jaw*0.008 + press, sample.round*0.004]
            case .upper: delta = [0, sample.jaw*0.0015 - press, sample.round*0.004]
            case .corner: delta = [0, sample.smile*0.005, 0]
            }
            guard let value = Skeleton.Transform(translation: delta) else { throw RenderError.resources }
            locals[joint.rawValue] = value
        }
    }
}
