import AegisCore
import simd

/// Thirty seconds of headless playback at 24 Hz. All timing is local to
/// the lab. Seek from the absolute frame with no history of previous draws.
enum CharacterLabExchange {
    static func ramp(_ tick: Int, _ start: Int, _ end: Int) -> Float {
        let t = min(1, max(0, Float(tick - start) / Float(end - start)))
        return t * t * (3 - 2 * t)
    }

    static func pose(_ model: CharacterLabAsset, tick: Int, social: Skeleton.Pose) throws -> Skeleton.Pose {
        let motor: Skeleton.Pose
        let weight: Float
        switch tick {
        case 0..<96:
            motor = try model.motorPose(tick: tick, scenario: .conversation)
            weight = ramp(tick, 78, 95)
        case 96..<464:
            return social
        case 464..<576:
            motor = try model.motorPose(tick: max(0, tick - 480), scenario: .interaction)
            weight = 1 - ramp(tick, 464, 480)
        case 576..<720:
            motor = try model.motorPose(tick: min(95, tick - 576), scenario: .conversation, departing: true)
            weight = 0
        default:
            throw CharacterLabAsset.Failure.invalidPose
        }
        // Keep the head alive during approach and release. The hand and
        // wrist stay fully under the handle IK during contact.
        let attention = ramp(tick, 30, 78) * (1 - ramp(tick, 464, 496))
        guard let body = model.rig.blendedPose(from: motor, to: social, weight: weight),
              let result = model.rig.blendedPose(from: body, to: social, subtreeRoot: 3,
                  weight: attention) else { throw CharacterLabAsset.Failure.invalidPose }
        return result
    }
}

extension CharacterLabExchange {
    static func audit(_ model: CharacterLabAsset, attention: [[CharacterLabAttention.Frame]]) throws -> [String: Double] {
        typealias V = SIMD3<Float>
        guard let palm = model.motorPalm else { throw CharacterLabAsset.Failure.invalidPack }
        var travel: Float = 0, intrusion: Float = 0, error: Float = 0, drift: Float = 0
        var previous: V?
        for tick in 0..<720 {
            let conversation = try model.performancePose(tick: tick % 96, actor: 1, scenario: .conversation,
                                                         attention: attention)
            let sample = try pose(model, tick: tick, social: conversation)
            let root = sample.locals[0].translation
            if let previous { travel = max(travel, simd_distance(root, previous)) }
            previous = root
            guard let palette = model.rig.skinningMatrices(for: sample),
                  let globals = model.rig.globalMatrices(for: sample) else { throw CharacterLabAsset.Failure.invalidPose }
            intrusion = max(intrusion, try model.railIntrusion(palette) * 10)
            if (510...542).contains(tick) {
                let p = palette[10] * SIMD4(model.joints[10] + palm, 1)
                error = max(error, simd_distance(V(p.x, p.y, p.z), model.motorHandleCM + V(1.5, 0, 0)) * 10)
            }
            if (78...581).contains(tick) {
                for ankle in [7, 17] {
                    let point = globals[ankle].columns.3
                    let x = (ankle == 7 ? 10 : Float(-10)) * model.height / 175
                    drift = max(drift, simd_length(SIMD2(point.x - x, point.z)) * 10)
                }
            }
        }
        guard travel < 8, error <= 5, intrusion < 1, drift <= 5 else {
            throw CharacterLabAsset.Failure.invalidPose
        }
        return ["routeRootStepCM": Double(travel), "routePalmErrorMM": Double(error),
                "routeRailIntrusionMM": Double(intrusion), "routeStanceDriftMM": Double(drift)]
    }
}
