import AegisCore
import Foundation
import simd

/// The three turns use one shared clock. Speech cues are authored and
/// silent. PCM frame indexing exercises seeks without requiring audio I/O.
private enum LabTake {
    typealias V = SIMD3<Float>
    typealias Cue = FacialPerformance.Viseme.Articulation
    static let cues: [[(Int, Cue)]] = (0..<3).map { actor in
        let groups: [[Cue]] = [
            [.bilabial, .openVowel, .spreadVowel, .bilabial, .roundedVowel, .labiodental, .rest],
            [.rest, .spreadVowel, .labiodental, .openVowel, .bilabial, .spreadVowel, .rest],
            [.rest, .roundedVowel, .bilabial, .spreadVowel, .openVowel, .roundedVowel, .rest]
        ]
        let times = [0, 4, 9, 13, 17, 24, 30]
        return Array(zip(times, groups[actor]))
    }
    static let tracks: [FacialPerformance?] = (0..<3).map { actor in
        let blink = UInt32(41 + actor * 4)
        let expression: [FacialPerformance.Expression] = [
            .init(tick: 0, smile: 0.24, brow: 0.33),
            .init(tick: 8, gaze: [0.26, 0.06], smile: 0.46, brow: 0.67),
            .init(tick: 21, gaze: [-0.12, 0.08], smile: 0.22, brow: 0.12),
            .init(tick: 32, smile: 0.39, brow: -0.18),
            .init(tick: blink - 2, gaze: [0, -0.2], smile: 0.48),
            .init(tick: blink, blink: 1, smile: 0.5),
            .init(tick: blink + 3, smile: 0.56, brow: 0.37),
            .init(tick: 63, smile: 0.19),
            .init(tick: 76, gaze: [-0.24, -0.2], smile: 0.1, brow: -0.32),
            .init(tick: 96, smile: 0.24, brow: 0.33)
        ]
        let visemes = cues[actor].map { FacialPerformance.Viseme(tick: UInt32($0.0), articulation: $0.1) }
        return FacialPerformance(expressions: expression, visemes: visemes, maximumKeys: 20)
    }

    struct Weather {
        let hair, fabric: V
        let wetness, effort: Float
    }

    // Pre-roll one loop. Fixed tick seeks subsequently cost one table lookup.
    static let weather: [Weather] = {
        guard var hair = PinnedSurfaceGuide(length: 0.055, maximumDeflection: 0.012, angularFrequency: 23),
              var fabric = PinnedSurfaceGuide(length: 0.12, maximumDeflection: 0.017, angularFrequency: 14)
        else { return [] }
        guard let rates = SceneAtmosphereExposure.Configuration(exposureTimeConstantSeconds: 1,
                wettingRatePerSecond: 3.5, dryingRatePerSecond: 1.1),
              var moisture = SurfaceMoisture(configuration: rates, initialWetness: 0),
              let rain = EnvironmentWeather(windXCentimetersPerSecond: 0, windZCentimetersPerSecond: 0,
                                             rainPermille: 1000, wetnessPermille: 0)
        else { return [] }
        var response = DampedResponse3()
        var result = [Weather]()
        for tick in 0..<192 {
            let phase = Float(tick % 96) * (.pi / 48)
            let exposure = max(0, -cos(phase))
            guard moisture.advance(weather: rain, exposure: Double(exposure), seconds: 1 / 24) else { return [] }
            let wet = Float(moisture.wetness)
            let wind = 0.87 * sin(phase) + 0.3 * sin(phase * 5)
            let sway = cos(phase * 4)
            let hairForce = (wind + 0.13 * sway) * (1 - 0.48 * wet)
            let fabricForce = (wind - 0.2 * sway) * (1 - 0.28 * wet)
            guard hair.advance(lateral: hairForce * 0.012, outward: abs(wind) * 0.002, seconds: 1 / 24),
                  fabric.advance(lateral: fabricForce * 0.007, outward: abs(fabricForce) * 0.016, seconds: 1 / 24)
            else { return [] }
            // Presentation-only effort follows the treadmill take. Retain
            // some breath after the stop without using gameplay stamina.
            let gait = CharacterLabAsset.gaitAmount(tick % 96)
            guard response.advance(toward: [gait, 0, 0], angularFrequency: 5, seconds: 1 / 24)
            else { return [] }
            if tick >= 96 {
                result.append(Weather(hair: hair.offset, fabric: fabric.offset, wetness: wet, effort: response.value.x))
            }
        }
        return result
    }()
}

extension CharacterLabAsset {
    static func authoredTurn(actor: Int, tick: Int) -> FacialPerformance.Sample? {
        guard LabTake.tracks.indices.contains(actor), (0..<96).contains(tick) else { return nil }
        let local = (tick + 96 - actor * 32) % 96
        return LabTake.tracks[actor]?.sample(audioFrame: UInt64(local * 2000), sampleRate: 48000, ticksPerSecond: 24)
    }

    static func conversationPlacement(_ index: Int) -> V {
        let side = Float(index - 1)
        return [side * 0.74, 0, abs(side) * 0.24]
    }

    static func performanceWetness(tick: Int) -> Float {
        guard tick >= 0, LabTake.weather.count == 96 else { return 0 }
        return LabTake.weather[tick % 96].wetness
    }

    func performancePose(tick: Int, actor: Int, scenario: CharacterLabScenario,
                         attention: [[CharacterLabAttention.Frame]] = [], swingAllowance: Float = 0) throws -> Skeleton.Pose {
        guard tick >= 0, (0..<64).contains(actor), tissueLoops.count == 4 else { throw Failure.invalidPose }
        let group = scenario == .conversation
        let index = group ? actor % 3 + 1 : 0
        let frame = (tick % 96 + (group ? 0 : actor * 17)) % 96
        guard tissueLoops[index].count == 96 else { throw Failure.invalidPose }
        return try fittedPerformance(tick: tick, actor: actor, scenario: scenario,
                                     tissue: tissueLoops[index][frame], attention: attention, swingAllowance: swingAllowance).pose
    }

    func bakeTissue() throws -> [[SIMD2<Float>]] {
        try (0..<4).map { index in
            let samples = try (0..<96).map { tick in
                try fittedPerformance(tick: tick, actor: max(0, index - 1),
                                      scenario: index == 0 ? .environment : .conversation,
                                      tissue: .zero, attention: CharacterLabAttention.level).activation
            }
            guard let loop = SoftTissueResponse.loop(activation: samples, ticksPerSecond: 24, angularFrequency: 18)
            else { throw Failure.invalidPose }
            return loop
        }
    }

    private func fittedPerformance(tick: Int, actor: Int, scenario: CharacterLabScenario,
                                   tissue: SIMD2<Float>, attention: [[CharacterLabAttention.Frame]],
                                   swingAllowance: Float = 0) throws -> (pose: Skeleton.Pose, activation: SIMD2<Float>) {
        guard rig.joints.count == PerformanceJoint.count else { throw Failure.invalidPose }
        let now = tick % 96
        let role = actor % 3
        let group = scenario == .conversation
        let local = group ? now : (now + actor * 17) % 96
        let sway = group ? 1.15 * sin(Float((now + role * 23) % 96) * (.pi / 48)) : 0
        var locals = try pose(tick: group ? 0 : local, articulateArms: true,
                              stanceShiftCM: group ? sway : nil, swingAllowance: swingAllowance).locals
        let x = V(1, 0, 0), y = V(0, 1, 0)
        func adjust(_ i: Int, _ axis: V, _ angle: Float, _ shift: V = .zero) throws {
            let prior = locals[i]
            let turn = simd_quatf(angle: angle, axis: axis) * simd_quatf(vector: prior.rotationXYZW)
            guard let updated = Skeleton.Transform(
                translation: prior.translation + shift, rotationXYZW: turn.vector, scale: prior.scale
            ) else { throw Failure.invalidPose }
            locals[i] = updated
        }
        if group {
            let t = (now + 96 - role * 32) % 96
            guard attention.count == 3, attention[role].count == 96 else { throw Failure.invalidPose }
            let response = attention[role][now]
            let aim = response.acting
            let face = aim.expression.sample
            let focusCM = aim.expression.focusMetres * 100
            func ease(_ v: Float) -> Float {
                let f = min(1, max(0, v))
                return f * f * (3 - 2 * f)
            }
            // Return smoothly to the authored loop at a manual scrub wrap.
            let blend = ease(Float(min(now,96-now)) / 8)
            let authoredBreath = sin(Float(t) * (.pi / 48))
            let breath = authoredBreath + 0.48 * blend * (aim.breath - authoredBreath)
            let beat = ease(Float(t) / 10) * ease(Float(31 - t) / 14)
            let nod = ease(1 - abs(Float(t - 52 - role * 3)) / 8)
            try adjust(1, y, aim.torso.x)
            try adjust(2, x, -aim.torso.y + beat * 0.045 + breath * 0.013, [0, 0.23 * breath, 0])
            try adjust(3, y, aim.head.x)
            try adjust(4, x, -aim.head.y + nod * 0.145 - beat * 0.057)
            try adjust(PerformanceJoint.jaw.rawValue, x, 0.085 * face.jaw)
            // Crown and cloth roots stay pinned. The loose ends lag the
            // head turn, then reverse as it brakes. Angles are in radians,
            // translations in the fitted rig's centimetres.
            let drift = response.lag
            try adjust(PerformanceJoint.hair.rawValue, x, 0, [drift, 0, 0.18 * nod])
            try adjust(PerformanceJoint.fabric.rawValue, x, 0, [0.25 * drift, 0, 0.19 * breath])
            try adjust(PerformanceJoint.forehead.rawValue, x, 0, [0, 0, -0.095 * max(0, face.brow)])
            let pitch = face.gaze.y * 0.30
            guard let lids = face.eyelidTravel(pitchRadians: pitch) else { throw Failure.invalidPose }
            // Narrow the mouth briefly at authored lip contacts, never at silent rest.
            var seal: Float = 0
            for (contact, cue) in LabTake.cues[role] where cue == .bilabial {
                seal = max(seal, ease(1 - Float(abs(t - contact)) / 3))
            }
            let handBeat = ease(Float(t - 3) / 10) * ease(Float(34 - t) / 14)
            for base in [5, 15] {
                let side: Float = base == 5 ? 1 : -1
                // Both eyes focus at the conversational distance. Track down-gaze
                // with the upper lid while preserving the authored closed endpoint.
                let convergence = atan2(abs(joints[base + 6].x), focusCM)
                try adjust(base + 6, y, face.gaze.x * 0.44 - side * (convergence - Self.restingVergence))
                try adjust(base + 6, x, -pitch)
                let upper = lids.upper
                try adjust(base + 7, x, 0, [0, -upper, upper * 0.16])
                let lower = lids.lower
                try adjust(base == 5 ? 25 : 26, x, 0, [0, lower, lower * 0.18])
                let bias = side * (role == 1 ? -1 : 1)
                let smile = face.smile * (1 + 0.09 * bias * beat)
                let width = side * (smile * (0.39 - 0.12 * face.round) - face.round * 0.32 - seal * 0.085)
                let lift = smile * 0.31 - face.jaw * 0.07
                try adjust(base + 8, x, 0, [width, lift, face.round * 0.3 - seal * 0.045])
                let cheek: PerformanceJoint = base == 5 ? .leftCheek : .rightCheek
                let cheekLift = smile * (1 - 0.32 * face.jaw)
                try adjust(cheek.rawValue, x, 0, [side * 0.07 * cheekLift, 0.19 * cheekLift,
                                                  0.09 * cheekLift + 0.04 * face.round])
                let accent = bias * 0.05 * beat * (1 - face.blink)
                try adjust(base + 9, x, 0, [0, face.brow * 0.28 + accent, 0])
                let emphasis: Float = role == (base == 5 ? 1 : 0) || role == 2 ? 1 : 0.22
                let gesture = beat * emphasis
                let liftAngle = 0.31 * gesture
                // Keep the elbow near the ribs as the forearm swings forward.
                // A small shoulder rise anticipates the wrist accent.
                let rise = 0.44 * gesture + 0.09 * breath
                try adjust(base + 3, x, -liftAngle, [0, rise, 0])
                try adjust(base + 3, [0, 0, 1], -side * (0.04 + 0.18 * gesture))
                let shoulder: PerformanceJoint = base == 5 ? .leftDeltoid : .rightDeltoid
                let cap = sin(liftAngle) / sin(Float(0.31))
                try adjust(shoulder.rawValue, x, 0, V(side * 0.17, 0.2, 0.07) * cap)
                try adjust(base + 4, x, -0.68 * gesture)
                try adjust(base + 5, y, side * 0.23 * handBeat * emphasis)
                try adjust(base + 5, x, 0.15 * (gesture - handBeat * emphasis))
            }
        } else if scenario == .environment || scenario == .population {
            guard LabTake.weather.count == 96 else { throw Failure.invalidPose }
            let weather = LabTake.weather[local]
            let breath = sin(Float(local) * (.pi / 24)) * (0.08 + 0.22 * weather.effort)
            try adjust(2, x, 0.024 * breath, [0, breath, 0])
            try adjust(PerformanceJoint.hair.rawValue, x, 0, weather.hair * 100)
            try adjust(PerformanceJoint.fabric.rawValue, x, 0, weather.fabric * 100)
        }
        // Flexion-driven anterior sleeve/arm bulge, bounded to 4 mm.
        var activation = SIMD2<Float>.zero
        for (elbow, control) in [(9, PerformanceJoint.leftArm), (19, .rightArm)] {
            let upper = joints[elbow] - joints[elbow - 1]
            let lower = joints[elbow + 1] - joints[elbow]
            guard let driver = LimbFlexion(proximal: upper, distal: lower),
                  let contraction = driver.activation(relativeRotation: locals[elbow].rotationXYZW)
            else { throw Failure.invalidPose }
            // Displace across the fitted arm, with a small slide toward the shoulder.
            let along = simd_normalize(upper)
            let anterior = V(0, 0, 1) - along * along.z
            guard simd_length_squared(anterior) > 1e-6 else { throw Failure.invalidPose }
            let response = simd_normalize(anterior) * 0.38 - along * 0.10
            try adjust(control.rawValue, x, 0, response * contraction)
            let side = elbow == 9 ? 0 : 1
            activation[side] = contraction
            let rear: PerformanceJoint = side == 0 ? .leftTissue : .rightTissue
            // Rear-arm compression follows the opposing muscle with a lag.
            // The masks are disjoint and the delayed shift stays below 2 mm.
            let compression = simd_normalize(anterior) * 0.15 + along * 0.11
            try adjust(rear.rawValue, x, 0, compression * tissue[side])
        }
        guard let result = rig.pose(localTransforms: locals) else { throw Failure.invalidPose }
        return (result, activation)
    }
}

extension CharacterLabAsset {
    /// Probe the strongest weighted vertex of each control against the same
    /// vertex with that weight returned to its parent. Distances are in mm.
    func auditPerformance(scenario: CharacterLabScenario, attention: [[CharacterLabAttention.Frame]]) throws -> [String: Double] {
        guard rig.joints.count == PerformanceJoint.count else { throw Failure.invalidPack }
        var probes = [Int: (point: SIMD4<Float>, weight: Float)]()
        for (_, part) in bindings {
            for (vertex, row) in zip(part.mesh.vertices, part.influences) {
                for i in row.weights.indices where row.weights[i] > 0 {
                    let index = Int(row.jointIndices[i])
                    guard index >= PerformanceJoint.jaw.rawValue,
                          row.weights[i] > (probes[index]?.weight ?? 0) else { continue }
                    probes[index] = (SIMD4(vertex.position, 1), row.weights[i])
                }
            }
        }
        let conversation = scenario == .conversation
        let actors = conversation ? 3 : 1
        var peaks = [Int: Float]()
        var glances = 0, speaking = 0, listening = 0, closures = 0
        var largestStep: Float = 0, ankleDrift: Float = 0, sway: Float = 0
        for actor in 0..<actors {
            let start = try performancePose(tick: 0, actor: actor, scenario: scenario, attention: attention)
            guard let rest = rig.globalMatrices(for: start) else { throw Failure.invalidPose }
            var previous = try performancePose(tick: 95, actor: actor, scenario: scenario, attention: attention)
            for tick in 0..<96 {
                let sample = try performancePose(tick: tick, actor: actor, scenario: scenario, attention: attention)
                guard let palette = rig.skinningMatrices(for: sample),
                      try performancePose(tick: tick + 96, actor: actor, scenario: scenario, attention: attention).locals == sample.locals
                else { throw Failure.invalidPose }
                for (index, probe) in probes {
                    guard let parent = rig.joints[index].parentIndex else { throw Failure.invalidPack }
                    let travel = simd_distance(palette[index] * probe.point, palette[parent] * probe.point)
                    peaks[index] = max(peaks[index] ?? 0, travel * probe.weight * 10)
                }
                for control in [PerformanceJoint.hair, .fabric] {
                    let i = control.rawValue
                    let step = simd_distance(previous.locals[i].translation, sample.locals[i].translation)
                    largestStep = max(largestStep, step * 10)
                }
                if conversation {
                    guard let globals = rig.globalMatrices(for: sample) else { throw Failure.invalidPose }
                    for foot in [7, 17] {
                        let distance = simd_distance(globals[foot].columns.3, rest[foot].columns.3)
                        ankleDrift = max(ankleDrift, distance * 10)
                    }
                    sway = max(sway, abs(sample.locals[0].translation.x - joints[0].x) * 10)
                    let cue = attention[actor][tick].pose
                    let speaker = tick / 32
                    let primary = actor == speaker ? (speaker + 1) % 3 : speaker
                    let glance = actor != speaker && (14 + actor ... 20).contains(tick % 32)
                    guard cue.targetID == (glance ? 4 : UInt64(primary + 1)),
                          cue.targetEvaluations <= 3 else { throw Failure.invalidPose }
                    if glance { glances += 1 }
                    let jaw = sample.locals[PerformanceJoint.jaw.rawValue]
                    let closed = jaw == rig.joints[PerformanceJoint.jaw.rawValue].restLocal
                    let inTurn = tick / 32 == actor
                    guard inTurn || closed else { throw Failure.invalidPose }
                    if !closed { speaking += 1 }
                    if !inTurn {
                        let pitch = simd_quatf(vector: sample.locals[4].rotationXYZW)
                        let nod = 2 * atan2(pitch.imag.x, pitch.real) + cue.head.y
                        if nod > 0.005 { listening += 1 }
                    }
                    if sample.locals[12].translation.y <= rig.joints[12].restLocal.translation.y - 0.99 {
                        closures += 1
                    }
                }
                previous = sample
            }
        }
        func peak(_ control: PerformanceJoint) -> Float { peaks[control.rawValue] ?? 0 }
        let arm = max(peak(.leftArm), peak(.rightArm))
        guard arm > 0.001, arm <= 4.01 else { throw Failure.invalidPose }
        var report = ["performancePoseChecks": Double(actors * 96), "armCorrectiveProbeMM": Double(arm)]
        for control in [PerformanceJoint.leftTissue, .rightTissue] {
            let displacement = peak(control)
            guard displacement > 0.001, displacement <= 2 else { throw Failure.invalidPose }
            report[control == .leftTissue ? "leftTissueMM" : "rightTissueMM"] = Double(displacement)
        }
        if conversation {
            guard speaking > 48, listening > 12, closures == 3, peak(.jaw) > 1 else { throw Failure.invalidPose }
            for control in [PerformanceJoint.leftCheek, .rightCheek] {
                guard peak(control) > 0.001, peak(control) <= 2.5 else { throw Failure.invalidPose }
                report[control == .leftCheek ? "leftCheekMM" : "rightCheekMM"] = Double(peak(control))
            }
            for control in [PerformanceJoint.leftDeltoid, .rightDeltoid, .forehead] {
                let limit: Float = control == .forehead ? 1 : 3
                guard peak(control) > 0.001, peak(control) < limit else { throw Failure.invalidPose }
                report["\(control)MM"] = Double(peak(control))
            }
            guard ankleDrift < 1, sway > 10, sway < 12 else { throw Failure.invalidPose }
            report["ankleDriftMM"] = Double(ankleDrift)
            report["standingShiftMM"] = Double(sway)
            report["distractionActorTicks"] = Double(glances)
            report["jawProbeMM"] = Double(peak(.jaw))
            report["articulatingActorTicks"] = Double(speaking)
            report["listenerNodTicks"] = Double(listening)
            report["blinkClosures"] = Double(closures)
        } else {
            guard peak(.hair) > 0.1, peak(.hair) <= 12.2,
                  peak(.fabric) > 0.1, peak(.fabric) <= 17.2, largestStep < 8
            else { throw Failure.invalidPose }
            let retained = Self.performanceWetness(tick: 72)
            let drying = Self.performanceWetness(tick: 95)
            guard retained > drying, drying > 0 else { throw Failure.invalidPose }
            let residual = LabTake.weather[57].effort
            guard residual > LabTake.weather[95].effort, residual > 0 else { throw Failure.invalidPose }
            report["effortAtStop"] = Double(residual)
            report["effortAtRest"] = Double(LabTake.weather[95].effort)
            report["rainStopWetness"] = Double(retained)
            report["dryingWetness"] = Double(drying)
            report["hairProbeMM"] = Double(peak(.hair))
            report["fabricProbeMM"] = Double(peak(.fabric))
            report["guideStepMM"] = Double(largestStep)
        }
        return report
    }
}
