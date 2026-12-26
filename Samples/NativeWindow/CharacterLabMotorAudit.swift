import AegisCore
import simd

extension CharacterLabAsset {
    static func metres(_ local: Skeleton.Transform) throws -> Skeleton.Transform {
        guard let transform = Skeleton.Transform(translation: local.translation / 100, rotationXYZW: local.rotationXYZW)
        else { throw Failure.invalidPose }
        return transform
    }

    /// The existing ACL palette uses cm. Bind a metre-space copy for the
    /// engine's mass and balance API. These are authored diagnostic masses,
    /// not a measured body composition or a calibrated anatomical reference.
    static func motorBody(rig: Skeleton, joints: [V], height: Float) throws -> SkeletalBody {
        guard joints.count >= 21, rig.joints.count >= 21 else { throw Failure.invalidPack }
        let bones = try rig.joints.map {
            Skeleton.Joint(id: $0.id, parentIndex: $0.parentIndex, restLocal: try metres($0.restLocal))
        }
        // Geometrically similar authored presets, normalized to 70 kg at 175 cm.
        // Winter table 3.1 supplies fractions, not an individual measurement.
        let scale = Double(height) / 175
        let total = 70 * scale * scale * scale
        var masses = [SkeletalBody.Segment]()
        func add(_ index: Int, _ fraction: Double, _ center: V) {
            masses.append(.init(jointID: bones[index].id, kilograms: total * fraction, localCenter: center / 100))
        }
        // Distribute the trunk over the fitted spine rather than a single rigid link.
        let lengths = (0..<3).map { simd_distance(joints[$0], joints[$0 + 1]) }
        let trunk = lengths.reduce(0, +)
        guard trunk > 0, joints[4].y > joints[3].y else { throw Failure.invalidPack }
        for i in 0..<3 {
            guard joints[i + 1].y > joints[i].y else { throw Failure.invalidPack }
            add(i, 0.497 * Double(lengths[i]) / Double(trunk), (joints[i + 1] - joints[i]) / 2)
        }
        add(4, 0.081, .zero)
        for base in [5, 15] {
            let hip = joints[base], knee = joints[base + 1], ankle = joints[base + 2]
            guard hip.y > knee.y, knee.y > ankle.y, ankle.y > 0 else { throw Failure.invalidPack }
            add(base, 0.100, (knee - hip) * 0.433)
            add(base + 1, 0.0465, (ankle - knee) * 0.433)
            // ACL lacks metatarsal and knuckle joints. Keep these offsets authored.
            add(base + 2, 0.0145, [0, -ankle.y / 2, Float(scale) * 5])
            let elbow = joints[base + 4]
            add(base + 3, 0.028, (elbow - joints[base + 3]) * 0.436)
            add(base + 4, 0.016, (joints[base + 5] - elbow) * 0.430)
            add(base + 5, 0.006, [0, -4, 4] * Float(scale))
        }
        let markers = [7, 17].map { i in
            SkeletalBody.Landmark(id: UInt32(i), jointID: bones[i].id, localPoint: [0, -joints[i].y / 100, 0],
                                  localAxis: [0, 1, 0])
        }
        guard let skeleton = Skeleton(id: rig.id ^ 0x4d45545245, joints: bones, maximumJoints: PerformanceJoint.count),
              let body = SkeletalBody(version: 1, skeletonID: skeleton.id, skeleton: skeleton, source: .authored,
                                      kilograms: total, segments: masses, landmarks: markers)
        else { throw Failure.invalidPose }
        return body
    }

    func auditMotor(scenario: CharacterLabScenario) throws -> [String: Double] {
        guard let body = motorBody else { throw Failure.invalidPose }
        let shoes = bindings.map(\.1).filter { $0.mesh.materials[0].handle.rawValue == 3 }
        var rail: Float = 0, penetration: Float = 0, finalYaw: Float = 0
        var drift: Float = 0, vertical: Float = 0, hand: Float = 0, release: Float = 0
        var minMargin = Double.infinity, finalMargin = -Double.infinity
        var contacts = 0, airborne = 0, held = 0
        var largestAdvance: Float = 0, lowest: Float = .infinity, highest: Float = -.infinity
        var previous: V?
        var peakTransfer = 0.0, shifted = 0, lateralGain = 0.0
        var worstGain = Double.infinity
        var toeLift: Float = 0, toeDip: Float = 0
        let start = try motorPose(tick: 0, scenario: scenario)
        guard try motorPose(tick: 96, scenario: scenario).locals == start.locals else { throw Failure.invalidPose }
        for tick in 0..<96 {
            let pose = try motorPose(tick: tick, scenario: scenario)
            guard let palette = rig.skinningMatrices(for: pose),
                  let metric = body.skeleton.pose(localTransforms: try pose.locals.map(Self.metres)),
                  let sample = body.sample(metric) else { throw Failure.invalidPose }
            let root = pose.locals[0].translation
            if scenario == .movement {
                let baseline = try motorPose(tick: tick, scenario: scenario, transfer: false)
                let delta = root - baseline.locals[0].translation
                let mm = Double(simd_length(SIMD2(delta.x, delta.z))) * 10
                let left = try motorPlant(tick, ankle: 7, scenario: scenario)
                let right = try motorPlant(tick, ankle: 17, scenario: scenario)
                guard mm <= 20, left.planted != right.planted || mm == 0 else { throw Failure.invalidPose }
                peakTransfer = max(peakTransfer, mm)
                if mm > 0.001 {
                    guard let neutral = body.skeleton.pose(localTransforms: try baseline.locals.map(Self.metres)),
                          let original = body.sample(neutral) else { throw Failure.invalidPose }
                    let foot = left.planted ? left : right
                    let side = SIMD3<Double>(simd_quatf(angle: foot.yaw, axis: [0,1,0]).act([1,0,0]))
                    let target = SIMD3<Double>(foot.point) / 100
                    let gain = abs(simd_dot(original.centerOfMass - target, side))
                        - abs(simd_dot(sample.centerOfMass - target, side))
                    worstGain = min(worstGain, gain)
                    lateralGain += gain
                    shifted += 1
                }
            }
            if let previous { largestAdvance = max(largestAdvance, simd_distance(previous, root)) }
            if tick == 95 {
                let facing = simd_quatf(vector: pose.locals[0].rotationXYZW).act([0, 0, 1])
                finalYaw = atan2(facing.x, facing.z) * 180 / .pi
            }
            previous = root
            lowest = min(lowest, root.y)
            highest = max(highest, root.y)
            var support = [V]()
            for tip in [7, 17] {
                let foot = try motorPlant(tick, ankle: tip, scenario: scenario)
                guard let marker = sample.landmarks[UInt32(tip)] else { throw Failure.invalidPose }
                let heading = simd_quatf(angle: foot.yaw, axis: [0, 1, 0])
                if scenario == .movement {
                    // Inspect the solved foot, including its heading through the turn.
                    let forward = sample.globals[tip].columns.2
                    let right = sample.globals[tip].columns.0
                    let angle = atan2(-forward.y, simd_length(SIMD2(forward.x, forward.z)))
                    let tolerance: Float = 0.01 * .pi / 180
                    guard abs(angle - foot.pitch) < tolerance,
                          simd_distance(V(right.x, right.y, right.z), heading.act([1, 0, 0])) < tolerance
                    else { throw Failure.invalidPose }
                    // One independent lift probe on each rise. A global peak alone
                    // would still pass if either foot stayed flat for an entire step.
                    if (tip == 7 && (tick == 46 || tick == 70)) || (tip == 17 && tick == 58) {
                        guard -angle > 5 * .pi / 180 else { throw Failure.invalidPose }
                    }
                    toeLift = max(toeLift, -angle)
                    toeDip = max(toeDip, angle)
                }
                let residual = marker.point * 100 - foot.point
                var low = Float.infinity
                for shoe in shoes {
                    for (v, row) in zip(shoe.mesh.vertices, shoe.influences) where (v.position.x > 0) == (tip == 7) {
                        var point = SIMD4<Float>.zero
                        for i in 0..<4 where row.weights[i] > 0 {
                            let m = palette[Int(row.jointIndices[i])]
                            point += (m * SIMD4(v.position, 1)) * row.weights[i]
                        }
                        low = min(low, point.y)
                        if foot.planted && v.position.y < 0.1 {
                            let expected = foot.point + heading.act(v.position - joints[tip])
                            drift = max(drift, simd_length(SIMD2(point.x - expected.x, point.z - expected.z)))
                        }
                    }
                }
                guard foot.planted else { continue }
                contacts += 1
                drift = max(drift, simd_length(SIMD2(residual.x, residual.z)))
                vertical = max(vertical, abs(low - foot.point.y))
                // Authored sole contact patch around the fitted ankle.
                for x: Float in [-4, 4] {
                    for z: Float in [-5, 15] {
                        support.append(marker.point + heading.act(V(x, 0, z)) / 100)
                    }
                }
            }
            if scenario == .movement {
                penetration = max(penetration, try stairIntrusion(palette, shoes: shoes))
            }
            if support.isEmpty {
                airborne += 1
            } else {
                guard let margin = sample.supportMargin(contacts: support) else { throw Failure.invalidPose }
                minMargin = min(minMargin, margin)
                if tick == 95 { finalMargin = margin }
            }
            if scenario == .interaction {
                guard let motorPalm else { throw Failure.invalidPose }
                let depth = try railIntrusion(palette)
                rail = max(rail, depth)
                let p = palette[10] * SIMD4(joints[10] + motorPalm, 1)
                let error = simd_distance(V(p.x, p.y, p.z), motorHandleCM + V(1.5, 0, 0))
                if (30...62).contains(tick) {
                    hand = max(hand, error)
                    held += 1
                }
                if tick == 95 { release = error }
            }
        }
        guard let previous, contacts > 0, drift <= 0.5, vertical < 0.1, finalMargin > 0 else { throw Failure.invalidPose }
        let travel = previous.z - start.locals[0].translation.z
        let excursion = highest - lowest
        var metrics = [
            "stanceSamples": Double(contacts), "maxStanceDriftMM": Double(drift) * 10,
            "maxSoleHeightErrorMM": Double(vertical) * 10, "minSupportMarginMM": minMargin * 1000,
            "endSupportMarginMM": finalMargin * 1000, "rootTravelZCM": Double(travel),
            "rootVerticalRangeCM": Double(excursion), "maxRootStepCM": Double(largestAdvance),
        ]
        switch scenario {
        case .movement:
            guard airborne > 0, travel > 280, previous.y - start.locals[0].translation.y > 20,
                  abs(finalYaw - 45) <= 0.1, penetration < 0.1
            else { throw Failure.invalidPose }
            guard shifted > 0, lateralGain > 0, worstGain >= 0 else { throw Failure.invalidPose }
            metrics["shiftedTicks"] = Double(shifted)
            metrics["peakPelvisTransferMM"] = peakTransfer
            metrics["worstLateralCOMGainMM"] = worstGain * 1000
            metrics["meanLateralCOMGainMM"] = lateralGain * 1000 / Double(shifted)
            metrics.merge(try auditSearch()) { old, _ in old }
            metrics["maxShoePenetrationMM"] = Double(penetration) * 10
            metrics["peakToeLiftDegrees"] = Double(toeLift) * 180 / .pi
            metrics["peakToeDipDegrees"] = Double(toeDip) * 180 / .pi
            metrics["finalTurnDegrees"] = Double(finalYaw)
            metrics["flightTicks"] = Double(airborne)
        case .interaction:
            metrics["maxRailPenetrationMM"] = Double(rail) * 10
            guard held == 33, hand <= 0.5, rail < 0.1, release > 20 else { throw Failure.invalidPose }
            metrics["maxPalmErrorMM"] = Double(hand) * 10
            metrics["holdTicks"] = Double(held)
            metrics["releasedDistanceCM"] = Double(release)
        case .recovery:
            guard minMargin < 0, travel > 30, excursion > 12 else { throw Failure.invalidPose }
        case .anatomy:
            guard excursion > 15, let rest = body.sampleWithSegments(body.skeleton.restPose)
            else { throw Failure.invalidPose }
            metrics["authoredMassKG"] = body.kilograms
            metrics["restCenterHeightCM"] = rest.sample.centerOfMass.y * 100
            for i in [0,1,2,3,4,5,6,7,8,9,10,15,16,17,18,19,20] {
                let p = rest.sample.globals[i].columns.3
                metrics["joint\(i)XCM"] = Double(p.x) * 100
                metrics["joint\(i)YCM"] = Double(p.y) * 100
                metrics["joint\(i)ZCM"] = Double(p.z) * 100
            }
            for segment in rest.segments {
                let key = "segment\(segment.jointID - 1)"
                metrics[key + "KG"] = segment.kilograms
                metrics[key + "XCM"] = segment.centerMetres.x * 100
                metrics[key + "YCM"] = segment.centerMetres.y * 100
                metrics[key + "ZCM"] = segment.centerMetres.z * 100
            }
        default: throw Failure.invalidPose
        }
        return metrics
    }
}

extension CharacterLabAsset {
    /// Clip every shoe triangle to each tread half-space. The lowest
    /// remaining Y is either a vertex or an edge crossing the riser.
    private func stairIntrusion(_ palette: [simd_float4x4], shoes: [SkinBinding]) throws -> Float {
        var depth: Float = 0
        for shoe in shoes {
            let points: [V] = zip(shoe.mesh.vertices, shoe.influences).map { vertex, row in
                var point = SIMD4<Float>.zero
                for j in 0..<4 where row.weights[j] > 0 {
                    point += (palette[Int(row.jointIndices[j])] * SIMD4(vertex.position, 1)) * row.weights[j]
                }
                return V(point.x, point.y, point.z)
            }
            guard points.allSatisfy({ abs($0.x) <= 80 && $0.z <= 340 }) else { throw Failure.invalidPose }
            let indices = shoe.mesh.indices
            for v in points { depth = max(depth, -v.y) }
            for step in motorStepsCM {
                for v in points where v.z >= step.front { depth = max(depth, step.top - v.y) }
                for i in stride(from: 0, to: indices.count, by: 3) {
                    for edge in 0..<3 {
                        let a = points[Int(indices[i+edge])]
                        let b = points[Int(indices[i+(edge+1)%3])]
                        guard (a.z < step.front) != (b.z < step.front) else { continue }
                        let t = (step.front - a.z) / (b.z - a.z)
                        depth = max(depth, step.top - (a.y + t * (b.y - a.y)))
                    }
                }
            }
        }
        return depth
    }

    /// Distance from the rail axis to the skinned hand and forearm triangles.
    /// Testing the entire XZ projection is conservative for cap-straddling faces.
    func railIntrusion(_ palette: [simd_float4x4]) throws -> Float {
        typealias P = SIMD2<Float>
        let rail = motorHandleCM
        var least: Float = .infinity
        func edge(_ a: P, _ b: P) -> Float {
            let d = b - a
            let l2 = simd_length_squared(d)
            let t = l2 == 0 ? 0 : max(0, min(1, -simd_dot(a, d) / l2))
            return simd_length_squared(a + t * d)
        }
        func cross(_ a: P, _ b: P) -> Float { a.x * b.y - a.y * b.x }
        for (_, part) in bindings where [1, 7].contains(part.mesh.materials[0].handle.rawValue) {
            let points: [V] = zip(part.mesh.vertices, part.influences).map { vertex, row in
                var p = SIMD4<Float>.zero
                for i in 0..<4 where row.weights[i] > 0 {
                    p += (palette[Int(row.jointIndices[i])] * SIMD4(vertex.position, 1)) * row.weights[i]
                }
                return V(p.x, p.y, p.z) - rail
            }
            let indices = part.mesh.indices
            for i in stride(from: 0, to: indices.count, by: 3) {
                let u = points[Int(indices[i])], v = points[Int(indices[i+1])], w = points[Int(indices[i+2])]
                if min(u.y,v.y,w.y) > 18 || max(u.y,v.y,w.y) < -rail.y { continue }
                let a = P(u.x,u.z), b = P(v.x,v.z), c = P(w.x,w.z)
                let x = cross(a,b), y = cross(b,c), z = cross(c,a)
                if min(x,y,z) > 0 || max(x,y,z) < 0 { return 1.5 }
                least = min(least, edge(a,b), edge(b,c), edge(c,a))
            }
        }
        guard least.isFinite else { throw Failure.invalidPose }
        return max(0, 1.5 - sqrt(least))
    }

    /// Use the sampled course to compare trajectory requests at accepted
    /// contacts. Counts measure full score evaluations, never wall-clock speed.
    private func auditSearch() throws -> [String:Double] {
        let clip = try take(.movement)
        let samples: [PoseSearch.Sample] = try (0..<90).map { tick in
            let l = try motorPlant(tick, ankle: 7, scenario: .movement).planted
            let r = try motorPlant(tick, ankle: 17, scenario: .movement).planted
            return .init(clip: 0, timeSeconds: Double(tick)/24, contact: l ? (r ? .both : .left) : (r ? .right : .airborne))
        }
        var search = try PoseSearch(skeleton: rig, clips: [clip], samples: samples,
                                    featureJoints: [6,7,16,17], horizonSeconds: 0.25)
        var scored = 0, pruned = 0
        // Requested displacement and rig are both expressed in cm.
        for foot: PoseSearch.Contact in [.left, .right, .both, .airborne] {
            for advance: Float in [0,15,36] {
                let match = try search.selectMeasured(displacementXZ: [0,advance], contact: foot,
                                                       trajectoryWeight: 0.8, fadeSeconds: 0.2)
                guard match.sample.contact == foot, match.examined > 0 else { throw Failure.invalidPose }
                scored += match.examined
                pruned += match.pruned
            }
        }
        guard scored + pruned == samples.count * 3 else { throw Failure.invalidPose }
        // Independent two-take control. Both feet are down at tick zero.
        // Keep each take in its own stage frame and inspect the actual playback.
        let clips = [clip, try take(.anatomy)]
        let starts = clips.indices.map { PoseSearch.Sample(clip: $0, timeSeconds: 0, contact: .both) }
        var library = try PoseSearch(skeleton: rig, clips: clips, samples: starts,
                                     featureJoints: [6,7,16,17], horizonSeconds: 0.25)
        for (advance, expected) in [(Float(0), 1), (Float(15), 0)] {
            let match = try library.select(displacementXZ: [0,advance], contact: .both,
                                           trajectoryWeight: 1, fadeSeconds: 0)
            guard match.clip == expected, library.advance(seconds: 0.25),
                  library.player.pose.locals == clips[expected].sample(at: 0.25)?.locals
            else { throw Failure.invalidPose }
        }
        return ["searchEvaluated": Double(scored), "searchPruned": Double(pruned),
                "matchedTakes": Double(clips.count)]
    }
}
