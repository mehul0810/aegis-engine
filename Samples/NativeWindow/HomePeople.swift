import Foundation
import simd

extension HomeBuilder {
    /// Original articulated figures for testing scale and motion at gameplay distance.
    /// The pool pose treads water, so its anchor is the waterline instead of the soles.
    mutating func person(
        at anchor: SIMD3<Float>, yaw: Float, female: Bool, phase: Float,
        walking: Bool, swimming: Bool, greeting: Bool
    ) {
        typealias Point = SIMD3<Float>
        let scale: Float = female ? 0.94 : 1
        // The head turns slightly toward the raised hand and settles with
        // the wrist. Rotate positions and normals about the same neck axis.
        let nod: Float = greeting ? 0.12 + 0.05*cos(phase*2) : 0
        let neck = Point(0,1.54,0)
        let turn = simd_quatf(angle:nod,axis:[0,1,0])
        let rotation = simd_quatf(angle:-yaw,axis:[0,1,0])
        let stride = walking || swimming ? sin(phase) : 0
        // The pelvis dips at double support. Compensate at the stance foot below.
        let lift: Float = swimming ? -1.44 + 0.022 * cos(phase) : -0.024 * stride * stride
        // Rest on one leg, leaving the other knee unlocked. The foot offsets
        // cancel the lateral pelvis translation to keep the soles planted.
        let resting = !walking && !swimming
        let support: Float = female ? 1 : -1
        let sway: Float = resting ? support * 0.043 : (walking ? -0.027 * cos(phase) : 0)
        func world(_ point: Point) -> Point {
            let local = point.y > neck.y && abs(point.x) < 0.14 ? neck + turn.act(point-neck) : point
            return anchor + rotation.act(local + Point(sway,lift,0)) * scale
        }

        // Cross sections run from bottom to top. Keep the same seam around each
        // joint, with a fallback axis for arms extending straight ahead.
        typealias Section = (center: Point, width: Float, depth: Float)
        func shape(_ finish: HomeFinish, _ count: Int, _ sections: [Section], along axis: Point = [0, 1, 0]) {
            let up = simd_normalize(axis)
            let reference: Point = abs(up.z) < 0.95 ? [0, 0, 1] : [0, 1, 0]
            let right = simd_normalize(simd_cross(up, reference))
            let back = simd_cross(right, up)
            var previous = [Point]()
            var previousNormals = [Point]()
            for (index, section) in sections.enumerated() {
                var ring = [Point]()
                var normals = [Point]()
                ring.reserveCapacity(count)
                normals.reserveCapacity(count)
                let lower = sections[max(index - 1, 0)]
                let upper = sections[min(index + 1, sections.count - 1)]
                for i in 0..<count {
                    let angle = Float(i) * (2 * Float.pi / Float(count))
                    let dx = right * (section.width * cos(angle))
                    let dz = back * (section.depth * sin(angle))
                    ring.append(world(section.center + dx + dz))

                    // Smooth around each elliptical ring and along its changing
                    // profile, keeping hard seams at hems and end caps.
                    let tangent = back * (section.depth * cos(angle)) - right * (section.width * sin(angle))
                    var slope = upper.center - lower.center
                    slope += right * ((upper.width - lower.width) * cos(angle))
                    slope += back * ((upper.depth - lower.depth) * sin(angle))
                    let n = simd_normalize(simd_cross(slope, tangent))
                    let head = section.center.y > neck.y && abs(section.center.x) < 0.14
                    normals.append(rotation.act(head ? turn.act(n) : n))
                }
                let center = world(section.center)
                for i in 0..<count {
                    let j = (i + 1) % count
                    if index == 0 {
                        triangle(finish, center, ring[i], ring[j])
                    } else {
                        smooth(finish, previous[i], ring[i], ring[j], previousNormals[i], normals[i], normals[j])
                        smooth(finish, previous[i], ring[j], previous[j], previousNormals[i], normals[j], previousNormals[j])
                    }
                    if index == sections.count - 1 {
                        triangle(finish, center, ring[j], ring[i])
                    }
                }
                previous = ring
                previousNormals = normals
            }
        }
        func limb(_ finish: HomeFinish, _ a: Point, _ b: Point, _ start: Float, _ middle: Float, _ end: Float) {
            let delta = b - a
            shape(finish, 8, [
                (a - delta * 0.045, start, start),
                (a + delta * 0.38, middle, middle * 1.06),
                (b + delta * 0.05, end, end)
            ], along: delta)
        }

        let shirt: HomeFinish = female ? .rust : .teal
        let shoulder: Float = female ? 0.173 : 0.202
        let waist: Float = female ? 0.135 : 0.163
        let hip: Float = female ? 0.183 : 0.171
        shape(.denim, 10, [
            ([0, 0.855, 0.01], hip * 0.51, 0.052),
            ([0, 0.895, 0.014], hip * 0.96, 0.106),
            ([0, 0.935, 0.014], hip, 0.122),
            ([0, 1.04, 0], waist, 0.106)
        ])
        shape(shirt, 12, [
            ([0, 0.96, 0.005], hip + 0.006, 0.132),
            ([0, 0.984, 0.005], hip + 0.01, 0.135),
            ([0, 1.025, 0.003], hip - 0.01, 0.112),
            ([0, 1.058, 0.008], hip - 0.012, 0.12),
            ([0, 1.105, 0], waist, 0.107),
            ([0, 1.29, -0.013], shoulder * 0.93, 0.133),
            ([0, 1.405, 0], shoulder + 0.019, 0.103),
            ([0, 1.46, 0.006], shoulder * 0.87, 0.081),
            ([0, 1.487, 0], 0.076, 0.071)
        ])
        shape(.linen, 12, [
            ([0, 1.478, 0], 0.092, 0.075),
            ([0, 1.495, 0], 0.073, 0.067)
        ])
        limb(.skin, [0, 1.465, 0], [0, 1.59, -0.01], 0.061, 0.053, 0.057)
        shape(.skin, 12, [
            ([0, 1.535, -0.059], 0.036, 0.041),
            ([0, 1.57, -0.031], 0.066, 0.082),
            ([0, 1.615, -0.022], 0.083, 0.098),
            ([0, 1.642, -0.023], 0.082, 0.091),
            ([0, 1.66, -0.023], 0.083, 0.098),
            ([0, 1.714, -0.017], 0.082, 0.094),
            ([0, 1.759, -0.013], 0.054, 0.065)
        ])
        shape(.hair, 12, [
            ([0, 1.574, 0.04], 0.066, 0.046),
            ([0, 1.658, 0.018], 0.093, 0.078),
            ([0.006, 1.689, -0.003], 0.092, 0.091),
            ([0, 1.718, -0.02], 0.096, 0.104),
            ([-0.009, 1.756, -0.024], 0.083, 0.093),
            ([-0.012, 1.774, -0.022], 0.062, 0.073),
            ([0, 1.781, -0.01], 0.033, 0.039)
        ])
        if female {
            shape(.hair, 8, [
                ([0, 1.635, 0.096], 0.032, 0.033),
                ([0, 1.69, 0.106], 0.062, 0.059),
                ([0, 1.745, 0.099], 0.031, 0.032)
            ])
        }
        shape(.skin, 6, [
            ([0, 1.604, -0.116], 0.016, 0.019),
            ([0, 1.653, -0.113], 0.008, 0.008)
        ])
        shape(.rust, 6, [
            ([0, 1.579, -0.111], 0.018, 0.005),
            ([0, 1.583, -0.111], 0.021, 0.006)
        ])

        for side: Float in [-1, 1] {
            let eyeX = side * 0.032
            // Taper the orbital ridge into the temple above the eye.
            shape(.skin, 6, [
                ([eyeX, 1.643, -0.097], 0.022, 0.011),
                ([eyeX, 1.652, -0.097], 0.027, 0.014),
                ([eyeX, 1.664, -0.094], 0.019, 0.010)
            ])
            shape(.cream, 6, [
                ([eyeX, 1.632, -0.105], 0.014, 0.006),
                ([eyeX, 1.641, -0.105], 0.016, 0.007)
            ])
            shape(.hair, 6, [
                ([eyeX, 1.632, -0.11], 0.005, 0.004),
                ([eyeX, 1.642, -0.11], 0.006, 0.004)
            ])
            shape(.hair, 6, [
                ([eyeX, 1.654, -0.108], 0.021, 0.009),
                ([eyeX, 1.66, -0.108], 0.018, 0.009)
            ])
            shape(.hair, 6, [
                ([side * 0.078, 1.629, -0.04], 0.009, 0.014),
                ([side * 0.077, 1.676, -0.044], 0.016, 0.028),
                ([side * 0.064, 1.723, -0.042], 0.028, 0.044)
            ])
            shape(.skin, 6, [
                ([side * 0.08, 1.608, -0.016], 0.008, 0.008),
                ([side * 0.083, 1.644, -0.016], 0.012, 0.015)
            ])

            let swing = stride * side
            let rise: Float = walking || swimming ? max(0, side * cos(phase)) : 0
            let relaxed = resting && side != support
            let x = side * (walking ? 0.071 : relaxed ? 0.13 : 0.094)
            let knee = Point(x - sway * 0.5, 0.5 + 0.062 * rise,
                             relaxed ? -0.112 : -0.036 - 0.15 * swing - 0.073 * rise)
            let ankle = Point(x - sway, 0.094 + 0.135 * rise - lift * (swimming ? 0 : 1),
                              relaxed ? -0.098 : -0.292 * swing)
            limb(.denim, [side * 0.094, 0.954, 0.015 - 0.038 * swing], knee, 0.086, 0.085, 0.063)
            limb(.denim, knee, ankle, 0.061, 0.069, 0.046)
            shape(.charcoal, 8, [
                (ankle + [0, -0.094, -0.066], 0.061, 0.142),
                (ankle + [0, -0.074, -0.066], 0.065, 0.147)
            ])
            shape(.cream, 8, [
                (ankle + [0, -0.076, -0.066], 0.061, 0.142),
                (ankle + [0, -0.042, -0.064], 0.063, 0.144),
                (ankle + [0, 0.013, -0.008], 0.052, 0.075)
            ])

            let root = Point(side * shoulder, 1.4 - side * sway * 0.28, 0.046 * swing)
            var elbow = Point(side * 0.236, 1.102, 0.032 + 0.126 * swing)
            var wrist = Point(side * 0.224, 0.863, -0.075 + 0.226 * swing)
            if greeting && side < 0 {
                elbow = [-0.404, 1.363, -0.164]
                wrist = [-0.41 + 0.068 * sin(phase * 2), 1.615, -0.221]
            } else if swimming {
                elbow = [side * 0.435, 1.306, -0.106]
                wrist = [side * 0.55, 1.387, -0.32 + 0.064 * swing]
            } else if relaxed {
                elbow = [side * 0.246, 1.12, 0.045]
                wrist = [side * 0.205, 0.916, -0.137]
            }
            let cuff = root + (elbow - root) * 0.61
            let sleeve = cuff - root
            shape(shirt, 8, [
                (root - sleeve * 0.29, 0.022, 0.026),
                (root - sleeve * 0.16, 0.062, 0.066),
                (root + sleeve * 0.11, 0.078, 0.086),
                (root + sleeve * 0.64, 0.081, 0.085),
                (cuff, 0.069, 0.072)
            ], along: sleeve)
            limb(.skin, cuff, elbow, 0.057, 0.054, 0.044)
            limb(.skin, elbow, wrist, 0.045, 0.048, 0.03)
            if side < 0 {
                let forearm = wrist - elbow
                shape(.charcoal, 8, [
                    (wrist - forearm * 0.19, 0.039, 0.041),
                    (wrist - forearm * 0.11, 0.037, 0.039)
                ], along: forearm)
            }
            let direction = simd_normalize(wrist - elbow)
            let open = greeting && side < 0
            let across = simd_normalize(simd_cross(direction, open ? Point(0,0,1) : Point(side,0,0)))
            let palm = wrist + direction * 0.078
            let lateral = simd_normalize(simd_cross(direction,across))
            shape(.skin, 6, [(wrist,0.03,0.028),(palm,open ? 0.039 : 0.022,open ? 0.019 : 0.039)], along:direction)
            for digit in 0..<4 {
                let offset = Float(digit)-1.5
                let knuckle = palm + across * (offset*0.018) - direction*0.006
                let length: Float = [0.074,0.084,0.079,0.062][digit]
                let tip = knuckle + direction*length + across*(open ? offset*0.009 : 0)
                    + lateral*(open ? 0.003 : 0.018)
                shape(.skin, 5, [(knuckle,0.009,0.01),(tip,0.006,0.007)], along:tip-knuckle)
            }
            let thumb = palm + (open ? across * 0.056 : Point(-side * 0.017, 0.01, -0.049))
            let base = wrist + Point(0, 0, -0.018)
            shape(.skin, 6, [(base, 0.016, 0.015), (thumb, 0.011, 0.01)], along: thumb - base)
        }
    }
}
