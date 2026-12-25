import AegisCore
import Foundation
import simd

/// The three turns use one shared clock. Speech cues are authored and
/// silent. PCM frame indexing exercises seeks without requiring audio I/O.
private enum LabTake {
    typealias V = SIMD3<Float>
    typealias Cue = FacialPerformance.Viseme.Articulation
    static let tracks: [FacialPerformance?] = (0..<3).map { actor in
        let groups: [[Cue]] = [
            [.bilabial, .openVowel, .spreadVowel, .bilabial, .roundedVowel, .labiodental, .rest],
            [.rest, .spreadVowel, .labiodental, .openVowel, .bilabial, .spreadVowel, .rest],
            [.rest, .roundedVowel, .bilabial, .spreadVowel, .openVowel, .roundedVowel, .rest]
        ]
        let times = [0, 4, 9, 13, 17, 24, 30]
        let cues = zip(times, groups[actor]).map {
            FacialPerformance.Viseme(tick: UInt32($0.0), articulation: $0.1)
        }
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
        return FacialPerformance(expressions: expression, visemes: cues, maximumKeys: 20)
    }

    struct Weather {
        let hair, fabric: V
        let wetness: Float
    }

    // Pre-roll one loop. Fixed tick seeks subsequently cost one table lookup.
    static let weather: [Weather] = {
        guard var hair = PinnedSurfaceGuide(length: 0.055, maximumDeflection: 0.012, angularFrequency: 23),
              var fabric = PinnedSurfaceGuide(length: 0.12, maximumDeflection: 0.017, angularFrequency: 14)
        else { return [] }
        var result = [Weather]()
        for tick in 0..<192 {
            let phase = Float(tick % 96) * (.pi / 48)
            let wet = (1 - cos(phase)) * 0.5
            let wind = 0.87 * sin(phase) + 0.3 * sin(phase * 5)
            let sway = cos(phase * 4)
            let hairForce = (wind + 0.13 * sway) * (1 - 0.48 * wet)
            let fabricForce = (wind - 0.2 * sway) * (1 - 0.28 * wet)
            guard hair.advance(lateral: hairForce * 0.012, outward: abs(wind) * 0.002, seconds: 1 / 24),
                  fabric.advance(lateral: fabricForce * 0.007, outward: abs(fabricForce) * 0.016, seconds: 1 / 24)
            else { return [] }
            if tick >= 96 { result.append(Weather(hair: hair.offset, fabric: fabric.offset, wetness: wet)) }
        }
        return result
    }()

    // Two visible participants compete for attention at each change of
    // speaker. Cache the bounded decisions so backward seeks have no state.
    static let attention: [[Float]] = {
        var directions = [[Float]]()
        for actor in 0..<3 {
            guard var npc = NPCDecision(memoryCapacity: 2, memoryTicks: 1, sightRadius: 4, cosHalfFOV: -1)
            else { return [] }
            var turns = [Float]()
            for speaker in 0..<3 {
                var stimuli = [NPCDecision.Stimulus]()
                for peer in 0..<3 where peer != actor {
                    let priority: Double = peer == speaker ? 1 : (peer == (speaker + 1) % 3 ? 0.7 : 0.3)
                    stimuli.append(.init(id: UInt64(peer + 1), cell: [peer, 0], visible: true,
                                         hearingRadius: 0, strength: priority))
                }
                guard let result = try? npc.advance(
                    tick: UInt64(speaker), observer: [actor, 0], facing: [0, 1], stimuli: stimuli,
                    grid: nil, routeExpansionBudget: 0, hasLineOfSight: { _, _ in true },
                    utility: { memory, _ in memory.strength }),
                    let target = result.attention, result.sightChecks == 2
                else { return [] }
                turns.append(target.cell.x > actor ? 1 : -1)
            }
            directions.append(turns)
        }
        return directions
    }()
}

extension CharacterLabAsset {
    static func performanceWetness(tick: Int) -> Float {
        guard tick >= 0, LabTake.weather.count == 96 else { return 0 }
        return LabTake.weather[tick % 96].wetness
    }

    func performancePose(tick: Int, actor: Int, scenario: CharacterLabScenario) throws -> Skeleton.Pose {
        guard tick >= 0, (0..<64).contains(actor), rig.joints.count == 32 else { throw Failure.invalidPose }
        let now = tick % 96
        let role = actor % 3
        let group = scenario == .conversation
        let local = group ? now : (now + actor * 17) % 96
        var locals = try pose(tick: group ? 0 : local).locals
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
            guard let face = LabTake.tracks[role]?.sample(
                audioFrame: UInt64(t * 2000), sampleRate: 48000, ticksPerSecond: 24)
            else { throw Failure.invalidPose }
            let turn = now / 32
            let phase = Float(now % 32)
            guard LabTake.attention.count == 3 else { throw Failure.invalidPose }
            let previous = LabTake.attention[role][(turn + 2) % 3]
            let next = LabTake.attention[role][turn]
            func ease(_ v: Float) -> Float {
                let f = min(1, max(0, v))
                return f * f * (3 - 2 * f)
            }
            let head = previous + (next - previous) * ease(phase / 9)
            let eyes = previous + (next - previous) * ease(phase / 3)
            let breath = sin(Float(t) * (.pi / 48))
            let beat = ease(Float(t) / 10) * ease(Float(31 - t) / 14)
            let nod = ease(1 - abs(Float(t - 52 - role * 3)) / 8)
            try adjust(1, y, head * 0.095)
            try adjust(2, x, beat * 0.045 + breath * 0.013, [0, 0.23 * breath, 0])
            try adjust(3, y, head * 0.43)
            try adjust(4, x, nod * 0.145 - beat * 0.057)
            try adjust(PerformanceJoint.jaw.rawValue, x, 0.085 * face.jaw)
            // Crown and cloth roots stay pinned. The loose ends lag the
            // head turn, then reverse as it brakes. Angles are in radians,
            // translations in the fitted rig's centimetres.
            let lag = (next - previous) * (ease((phase - 2) / 9) - ease(phase / 9))
            let rebound = (next - previous) * ease(1 - abs(phase - 13) / 4)
            let drift = 0.58 * lag + 0.055 * rebound
            try adjust(PerformanceJoint.hair.rawValue, x, 0, [drift, 0, 0.18 * nod])
            try adjust(PerformanceJoint.fabric.rawValue, x, 0, [0.25 * drift, 0, 0.19 * breath])
            let handBeat = ease(Float(t - 3) / 10) * ease(Float(34 - t) / 14)
            for base in [5, 15] {
                let side: Float = base == 5 ? 1 : -1
                try adjust(base + 6, y, eyes * 0.25 + face.gaze.x * 0.16)
                try adjust(base + 6, x, -face.gaze.y * 0.22)
                try adjust(base + 7, x, 0, [0, -face.blink, face.blink * 0.16])
                let lower = face.blink + (1 - face.blink) * 0.14 * face.smile
                try adjust(base == 5 ? 25 : 26, x, 0, [0, lower, lower * 0.18])
                let width = side * (face.smile * 0.39 - face.round * 0.32)
                try adjust(base + 8, x, 0, [width, face.smile * 0.31, face.round * 0.3])
                try adjust(base + 9, x, 0, [0, face.brow * 0.28, 0])
                let emphasis: Float = role == (base == 5 ? 1 : 0) || role == 2 ? 1 : 0.22
                let gesture = beat * emphasis
                try adjust(base + 3, x, -0.31 * gesture)
                try adjust(base + 4, x, -0.68 * gesture)
                try adjust(base + 5, y, side * 0.23 * handBeat * emphasis)
                try adjust(base + 5, x, 0.15 * (gesture - handBeat * emphasis))
            }
        } else if scenario == .environment || scenario == .population {
            guard LabTake.weather.count == 96 else { throw Failure.invalidPose }
            let weather = LabTake.weather[local]
            try adjust(PerformanceJoint.hair.rawValue, x, 0, weather.hair * 100)
            try adjust(PerformanceJoint.fabric.rawValue, x, 0, weather.fabric * 100)
        }
        // Flexion-driven anterior sleeve/arm bulge, bounded to 4 mm.
        for (elbow, control) in [(9, PerformanceJoint.leftArm), (19, .rightArm)] {
            let bend = simd_quatf(vector: locals[elbow].rotationXYZW).act(V(0, -1, 0))
            let contraction = min(1, max(0, 1 + bend.y))
            try adjust(control.rawValue, x, 0, [0, 0, 0.4 * contraction])
        }
        guard let result = rig.pose(localTransforms: locals) else { throw Failure.invalidPose }
        return result
    }
}

extension CharacterLabAsset {
    /// Probe the strongest weighted vertex of each control against the same
    /// vertex with that weight returned to its parent. Distances are in mm.
    func auditPerformance(scenario: CharacterLabScenario) throws -> [String: Double] {
        guard rig.joints.count == 32 else { throw Failure.invalidPack }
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
        var speaking = 0, listening = 0, closures = 0
        var largestStep: Float = 0
        for actor in 0..<actors {
            let start = try performancePose(tick: 0, actor: actor, scenario: scenario)
            var previous = try performancePose(tick: 95, actor: actor, scenario: scenario)
            for tick in 0..<96 {
                let sample = try performancePose(tick: tick, actor: actor, scenario: scenario)
                guard let palette = rig.skinningMatrices(for: sample),
                      try performancePose(tick: tick + 96, actor: actor, scenario: scenario).locals == sample.locals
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
                    let jaw = sample.locals[PerformanceJoint.jaw.rawValue]
                    let closed = jaw == rig.joints[PerformanceJoint.jaw.rawValue].restLocal
                    let inTurn = tick / 32 == actor
                    guard inTurn || closed else { throw Failure.invalidPose }
                    if !closed { speaking += 1 }
                    if !inTurn, sample.locals[4] != start.locals[4] { listening += 1 }
                    if sample.locals[12].translation.y <= start.locals[12].translation.y - 0.99 {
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
        if conversation {
            guard speaking > 48, listening > 12, closures == 3, peak(.jaw) > 1 else { throw Failure.invalidPose }
            report["jawProbeMM"] = Double(peak(.jaw))
            report["articulatingActorTicks"] = Double(speaking)
            report["listenerNodTicks"] = Double(listening)
            report["blinkClosures"] = Double(closures)
        } else {
            guard peak(.hair) > 0.1, peak(.hair) <= 12.2,
                  peak(.fabric) > 0.1, peak(.fabric) <= 17.2, largestStep < 8
            else { throw Failure.invalidPose }
            report["hairProbeMM"] = Double(peak(.hair))
            report["fabricProbeMM"] = Double(peak(.fabric))
            report["guideStepMM"] = Double(largestStep)
        }
        return report
    }
}
