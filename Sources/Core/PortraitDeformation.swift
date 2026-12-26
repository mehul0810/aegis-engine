import simd

extension PortraitAnatomy {
    /// Evaluate from neutral vertices each time. Never accumulate deltas in the
    /// posed mesh. The renderer checks the full candidate before installation.
    public func deform(_ vertex: SceneMesh.Vertex, region: Region,
                       pose: PortraitExpression) -> SceneMesh.Vertex? {
        guard vertex.tangent == nil, Self.containsBindPosition(vertex.position),
              (0.98...1.02).contains(simd_length_squared(vertex.normal)) else { return nil }
        let p = vertex.position
        let center = eye(for: p.x)
        let positive = center == positiveEye
        var point = p
        var normal = vertex.normal
        switch region {
        case .eyelashes:
            return lashVertex(positive: positive, uv: vertex.uv, pose: pose)
        case .lidMargin:
            return lidVertex(positive: positive, uv: vertex.uv, pose: pose)
        case .globe, .iris:
            let turn = eyeRotation(positive: positive, pose: pose)
            point = center + turn.act(p - center)
            normal = turn.act(normal)
        case .upperTeeth: return vertex
        case .lowerTeeth, .tongue:
            guard pose.jawOpening > 0 else { return vertex }
            let hinge = mouth + SIMD3<Float>(0, 0.023, -0.080)
            let turn = jawRotation(pose, weight: 1)
            point = hinge + turn.act(point - hinge)
            normal = turn.act(normal)
            if region == .tongue {
                let reach = pose.tongue * min(1, pose.jawOpening * 4)
                // The tongue must stay behind the fitted dental arch, even
                // on a narrow mouth during a partially open phoneme.
                let scale = min(1, mouthHalfWidth / 0.022)
                point += SIMD3<Float>(0, 0.007, 0.004) * (reach * scale)
            }
        case .face, .browAndLashes:
            let side: Float = positive ? 1 : -1
            let delta = p - center
            let sideSmile = pose.sample.smile * (1 + 0.16 * side * pose.asymmetry)
            if delta.z > -0.004 && abs(delta.x) < lidHalfWidth * 2.5 {
                let lift = pose.sample.brow * 0.004 + side * 0.0013 * pose.asymmetry
                let outside = smooth(lidHalfWidth, lidHalfWidth * 1.5, abs(delta.x))
                let above = smooth(upperOpening, upperOpening + 0.006, delta.y)
                let below = smooth(lowerOpening, lowerOpening + 0.006, -delta.y)
                let brow = bell((delta.y - 0.022) / 0.014) * bell(delta.x / 0.032) * max(outside, above)
                point.y += brow * lift
                point.x += brow * side * min(0, pose.sample.brow) * 0.002
                let cheek = bell((delta.y + 0.021) / 0.021) * bell(delta.x / 0.026) * max(outside, below)
                point.y += cheek * 0.0043 * sideSmile
                point.z += cheek * 0.0024 * sideSmile
                let mound = cheek * sideSmile
                normal.x += delta.x * (10 * mound)
                normal.y += (delta.y + 0.021) * (17 * mound)
                let x = side * delta.x / lidHalfWidth
                if abs(x) < 1.10, abs(delta.y) < 0.016, delta.z > 0.003 {
                    let lash = region == .browAndLashes && delta.y < 0.010
                    let change = lidChange(delta, across: x, positive: positive, pose: pose,
                                           lash: lash, facing: normal.z)
                    point += change
                    let angle = max(-0.64, min(0.64, -change.y / globeRadius))
                    normal = simd_quatf(angle: angle, axis: [1, 0, 0]).act(normal)
                }
            }
            if region == .face {
                moveLips(from: p, pose: pose, point: &point, normal: &normal)
            }
        }
        return .init(position: point, normal: simd_normalize(normal), uv: vertex.uv)
    }

    private func lidChange(_ d: SIMD3<Float>, across u: Float, positive: Bool,
                           pose: PortraitExpression, lash: Bool, facing: Float) -> SIMD3<Float> {
        let x = min(1, max(-1, u))
        guard let margins = lidMargins(positive: positive, across: x, pose: pose),
              let rest = lidMargins(positive: positive, across: x, pose: .neutral)
        else { return .zero }
        let shut = pose.closure(positive: positive)
        let mid = (rest.x + rest.y) * 0.5
        let top = d.y > mid
        let reference = top ? rest.x : rest.y
        let goal = top ? margins.x : margins.y
        let edge = abs(d.y - reference)
        let weight = (1 - smooth(0.003, top ? 0.011 : 0.008, edge)) * (1 - smooth(1.0, 1.1, abs(u)))
        let sign: Float = top ? 1 : -1
        // Compress only residual calibration error very near the rim. At
        // the landmarks the lids meet on the same seam without crossing.
        let band = 0.0012 + 0.0018 * smooth(0.5, 0.9, abs(x))
        let correction = (reference - d.y) * (1 - smooth(band, band + 0.002, edge))
        var travel = (goal - reference + 0.985 * shut * correction) * weight
        if lash {
            // The lash root follows the moving margin. Curl rotates outward
            // as the lid closes, so the tip cannot disappear behind the globe.
            let tip = d.y - reference
            travel = goal - reference - 0.66*tip + sign * 0.00014 - shut * max(0,tip)*0.42
        }
        let y = d.y + travel
        let radial2 = d.x * d.x + y * y
        // Account for the entire cap, including the chord beneath an edge
        // between lid vertices. The opening weight must not attenuate this
        // clearance during a blink. It controls vertical travel only.
        let rim = smooth(0.002, 0.005, d.z) * (1 - smooth(0.009, 0.016, abs(d.y)))
        let outside = lash ? 1 : smooth(-0.60, 0.15, facing)
        let gap = lidDepth(radial2, shut: shut, lash: lash) - d.z
        // Use a smooth maximum to avoid collapsing adjacent rows onto
        // exactly the same contact surface.
        var depth = 0.5 * (gap + sqrt(gap*gap + 0.00000064)) * rim
        if lash { depth += 0.00034 + shut * 0.00036 }
        return [0, travel, depth*outside]
    }

    func lidDepth(_ radial2: Float, shut: Float, lash: Bool = false) -> Float {
        let radius = globeRadius + (lash ? 0.0018 : 0.0009) + 0.00045 * shut
        let shell = sqrt(max(0, radius * radius - radial2))
        return shell + 0.00094 * bell(sqrt(radial2) / (irisRadius * 1.65))
    }

    private func jawRotation(_ pose: PortraitExpression, weight: Float) -> simd_quatf {
        simd_quatf(angle: 0.192 * pose.jawOpening * weight, axis: [1, 0, 0])
    }

    private func moveLips(from p: SIMD3<Float>, pose: PortraitExpression,
                          point: inout SIMD3<Float>, normal: inout SIMD3<Float>) {
        let delta = p - mouth
        guard (-0.092..<0.031).contains(delta.y), delta.z > -0.09 else { return }
        let x = delta.x / mouthHalfWidth
        let side: Float = x < 0 ? -1 : 1
        let seam = -0.0015 * min(1, x*x)
        let y = delta.y - seam
        let depth = smooth(-0.085, -0.030, delta.z) * smooth(-0.092, -0.045, delta.y)
        // At the seam the two lips can share a height. Their inward facing
        // normals distinguish the underside of the top lip from the lower rim.
        let edge = y - 0.0022 * normal.y * (1 - smooth(0.0017, 0.004, abs(y)))
        let spread = 0.00055 + 0.010 * smooth(0.53, 1.17, abs(x))
        // An opening tapers gradually toward the corners. Preserve the
        // full jaw arc below the lower lip and avoid a rectangular gap.
        let hingeWeight = 1 - 0.86 * smooth(0.27,1.12,abs(x)) * bell(y/0.022)
        let jaw = (1 - smooth(-spread, spread, edge)) * depth * (1 - smooth(0.76, 2.8, abs(x))) * hingeWeight
        if jaw > 0 && pose.jawOpening > 0 {
            let hinge = mouth + SIMD3<Float>(0, 0.023, -0.080)
            let turn = jawRotation(pose, weight: jaw)
            point = hinge + turn.act(point - hinge)
            normal = turn.act(normal)
        }
        let seal = (1 - smooth(0.0, 0.15, pose.jawOpening)) + 0.35 * pose.lipPress
        // Apply pressure to the rim, not the cheek lining behind it.
        // Closing that entire return can fold triangles at a corner.
        let rim = smooth(-0.0115, -0.0075, delta.z)
        let pressure = seal * (1 - smooth(0.85, 1.08, abs(x))) * bell(y / 0.006) * rim
        let sign: Float = edge >= 0 ? 1 : -1
        let distance = max(0, y * sign)
        let travel = sign * min(0.00235 * pressure, distance)
        let pressed = y - travel
        point.y -= travel

        // Corner travel is in metres. On a narrow mouth the cheek
        // needs a minimum run-out too, or smiling while spreading a
        // vowel can move an inner row past the adjacent outer row.
        let reach = abs(x) - 0.98
        let falloff: Float = reach > 0 ? min(1, mouthHalfWidth/0.022) : 1
        let corner = bell(reach * falloff / 0.81) * bell(pressed / 0.026) * depth
        let smile = pose.sample.smile * (1 + side * pose.asymmetry * 0.18)
        let lip = bell(x / 1.32) * bell(y / 0.018) * depth
        let round = pose.sample.round
        // Lift the centre of the vermilion along with the commissures.
        // Both sides of a closed seam receive the same central excursion.
        let arch = bell(x/1.17)
        let central = arch * bell(pressed/0.016) * depth
        let lift = 0.0028 * pose.sample.smile * (1 - 0.61 * round)
        point.x += side * corner * (0.0052 * smile - 0.004 * round)
        point.y += corner * (0.0088 * smile + side * 0.001 * pose.asymmetry)
        point.y += central * lift
        point.z += lip * 0.0055 * round - corner * 0.0031 * smile
        if let lips = pose.sample.lips {
            // Stretch a spread vowel without raising the corners as if
            // smiling. Keep a labiodental gesture on the lower lip and
            // release it completely as the two lips close.
            point.x += side * corner * (0.0024 * lips.spread)
            let lower = (1 - smooth(-0.001, 0.001, edge)) * bell((y+0.002)/0.009)
            let incisors = 1 - smooth(0.35,0.75,abs(x))
            let contact = lower * lip * incisors * lips.tuck * smooth(0,0.11,pose.jawOpening)
            point.y += 0.0012 * contact
            point.z -= 0.0021 * contact
        }

        // Opening tensions the wet edge under the upper lip. Use the
        // height *after* contact so a partial press cannot reverse rows.
        if pose.jawOpening > 0.15 && edge > 0 && delta.z > -0.004 && delta.z < 0.0045 {
            let seat = min(0.001, max(0.00065, 0.04*mouthHalfWidth))
            // Under tension the inner rim shares the centre's lift while
            // the outer lip keeps its full arch and corner motion.
            let residual = pressed - seat - (1-arch)*lift
            let centralRim = 1 - smooth(0.33, 0.75, abs(x))
            let contact = smooth(-0.004, -0.001, delta.z) * (1 - smooth(0.003, 0.0045, delta.z))
            // Use the same edge classification as the jaw. After the
            // ambiguous seam, tension depends only on bind position.
            let inner = smooth(0,0.00055,edge) * (1 - smooth(0.0003,0.0012,residual))
            let tension = smooth(0.15, 0.40, pose.jawOpening) * inner
            point.y -= 0.90 * residual * bell(residual/0.0028) * centralRim * contact * tension
        }
    }
}

private func smooth(_ a: Float, _ b: Float, _ value: Float) -> Float {
    let t = min(1, max(0, (value - a) / (b - a)))
    return t * t * (3 - 2 * t)
}

private func bell(_ x: Float) -> Float {
    let w = max(0, 1 - x*x)
    return w*w
}
