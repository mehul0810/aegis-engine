import Foundation
import simd

struct HomeHeadAttachment {
    let socket: HomePoint
    let turn, scale: Float
}

extension HomeBuilder {
    /// Original articulated figures for testing scale and motion at gameplay distance.
    /// The pool pose treads water, so its anchor is the waterline instead of the soles.
    mutating func person(
        female: Bool, phase: Float,
        walking: Bool, swimming: Bool, greeting: Bool
    ) -> HomeHeadAttachment {
        typealias Point = SIMD3<Float>
        let scale: Float = female ? 0.925 : 1
        // The head turns slightly toward the raised hand and settles with
        // the wrist. Rotate positions and normals about the same neck axis.
        let nod: Float = greeting ? 0.12 + 0.05*cos(phase*2) : 0
        let neck = Point(0,1.53,0)
        let stride = walking || swimming ? sin(phase) : 0
        // The pelvis dips at double support. Compensate at the stance foot below.
        let lift: Float = swimming ? -1.44 + 0.022 * cos(phase) : -0.024 * stride * stride
        // Rest on one leg, leaving the other knee unlocked. The foot offsets
        // cancel the lateral pelvis translation to keep the soles planted.
        let resting = !walking && !swimming
        let support: Float = female ? 1 : -1
        let sway: Float = resting ? support * 0.043 : (walking ? -0.027 * cos(phase) : 0)
        // Counterbalance the supporting hip with a small upper-body lean.
        // The relaxed torso follows the shoulders while the gaze stays forward.
        let bearing: Float = resting ? support * 0.098 : stride * 0.057
        let twist = simd_quatf(angle:bearing,axis:[0,1,0])
        func poseRotation(_ point: Point) -> simd_quatf {
            let t = min(1,max(0,(point.y-0.99)/0.31))
            return simd_slerp(simd_quatf(angle:0,axis:[0,1,0]),twist,t)
        }
        func world(_ point: Point) -> Point {
            let local = poseRotation(point).act(point)
            let lean = min(1,max(0,(point.y-1.02)/0.45))
            let offset = Point(sway * (1 - lean * 0.62),lift + sway * point.x * lean * 1.32,0)
            return (local + offset) * scale
        }

        // Cross sections run from bottom to top. Keep the same seam around each
        // joint, with a fallback axis for arms extending straight ahead.
        typealias Section = (center: Point, width: Float, depth: Float)
        func shape(_ finish: HomeFinish, _ count: Int, _ sections: [Section],
                   along axis: Point = [0, 1, 0], capTop: Bool = true, followCurve: Bool = false) {
            let up = simd_normalize(axis)
            let reference: Point = abs(up.z) < 0.95 ? [0, 0, 1] : [0, 1, 0]
            var tangentAxis = up
            var right = simd_normalize(simd_cross(up, reference))
            var previous = [Point]()
            var previousNormals = [Point]()
            for (index, section) in sections.enumerated() {
                var ring = [Point]()
                var normals = [Point]()
                ring.reserveCapacity(count)
                normals.reserveCapacity(count)
                let lower = sections[max(index - 1, 0)]
                let upper = sections[min(index + 1, sections.count - 1)]
                if followCurve {
                    // Transport one frame along the arm, avoiding separate
                    // cylinders and coincident caps on either side of the elbow.
                    let next = simd_normalize(upper.center-lower.center)
                    right = simd_quatf(from:tangentAxis,to:next).act(right)
                    tangentAxis = next
                }
                let back = simd_cross(right,tangentAxis)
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
                    normals.append(poseRotation(section.center).act(n))
                }
                let center = world(section.center)
                for i in 0..<count {
                    let j = (i + 1) % count
                    if index == 0 {
                        triangle(finish, center, ring[i], ring[j])
                    } else if finish == .clay || finish == .indigo {
                        // Parametrize the unposed garment, including both sides
                        // of the wrap seam. Swimming translates the entire body.
                        let u = Float(i)/Float(count), v = Float(index-1)/Float(sections.count-1)
                        let x = Float(i+1)/Float(count), y = Float(index)/Float(sections.count-1)
                        texturedTriangle(finish,previous[i],ring[i],ring[j],previousNormals[i],normals[i],normals[j],
                                         [u,v],[u,y],[x,y])
                        texturedTriangle(finish,previous[i],ring[j],previous[j],previousNormals[i],normals[j],previousNormals[j],
                                         [u,v],[x,y],[x,v])
                    } else {
                        smooth(finish, previous[i], ring[i], ring[j], previousNormals[i], normals[i], normals[j])
                        smooth(finish, previous[i], ring[j], previous[j], previousNormals[i], normals[j], previousNormals[j])
                    }
                    if capTop && index == sections.count - 1 {
                        triangle(finish, center, ring[j], ring[i])
                    }
                }
                previous = ring
                previousNormals = normals
            }
        }
        let shirt: HomeFinish = female ? .clay : .indigo
        let shoulder: Float = female ? 0.168 : 0.202
        let waist: Float = female ? 0.135 : 0.163
        let hip: Float = female ? 0.179 : 0.167
        shape(.denim, 10, [
            ([0, 0.839, 0.017], hip * 0.51, 0.046),
            ([0, 0.881, 0.02], hip * 0.96, 0.108),
            ([0, 0.923, 0.015], hip, 0.117),
            ([0, 0.985, 0.004], waist * 0.97, 0.098)
        ], capTop: false)
        // A rolled hem, two asymmetric compression folds, the rib cage
        // and upper shoulder are part of the same surface.
        let chest: Float = female ? 0.138 : 0.13
        shape(shirt, 14, [
            ([0, 0.949, 0.012], hip + 0.014, 0.133),
            ([0, 0.963, 0.012], hip + 0.019, 0.138),
            ([0, 1.001, 0.004], hip - 0.004, 0.117),
            ([-0.006, 1.026, 0.006], hip + 0.003, 0.125),
            ([0.004, 1.048, 0.008], waist + 0.012, 0.106),
            ([0.006, 1.062, 0.005], waist + 0.015, 0.112),
            ([0, 1.13, 0.004], waist, 0.103),
            ([0, 1.216, 0], shoulder * 0.90, 0.112),
            ([0, 1.295, -0.012], shoulder * 0.96, chest),
            ([0, 1.347, -0.006], shoulder * 0.99, chest - 0.006),
            ([0, 1.405, 0], shoulder + 0.013, 0.108),
            ([0, 1.45, 0.006], shoulder * 0.90, 0.086),
            ([0, 1.481, 0], 0.079, 0.069)
        ], capTop: false)
        shape(female ? .clay : .linen, 12, [
            ([0, 1.465, 0], 0.121, 0.088),
            ([0, 1.483, 0], 0.084, 0.074),
            ([0, 1.495, 0], 0.066, 0.062)
        ])
        shape(.skin, 10, [
            ([0,1.474,0],0.064,0.055),
            ([0,1.517,0.002],female ? 0.044 : 0.053,0.052),
            ([0,1.596,-0.008],0.058,0.062)
        ])

        for side: Float in [-1, 1] {
            let swing = stride * side
            let rise: Float = walking || swimming ? max(0, side * cos(phase)) : 0
            let relaxed = resting && side != support
            let x = side * (walking ? 0.071 : relaxed ? 0.13 : 0.094)
            let knee = Point(x - sway * 0.5, 0.5 + 0.062 * rise,
                             relaxed ? -0.112 : -0.036 - 0.15 * swing - 0.073 * rise)
            let ankle = Point(x - sway, 0.094 + 0.135 * rise - lift * (swimming ? 0 : 1),
                              relaxed ? -0.098 : -0.292 * swing)
            // One continuous trouser leg. Keep a bent-knee silhouette with
            // the crease in front and the calf fullness behind the shin.
            let thigh = Point(side * 0.087,0.924,0.009-0.026*swing)
            let shin = knee - ankle
            let quad = thigh - knee
            let cut: Float = female ? 0.91 : 1
            shape(.denim, 10, [
                (ankle + shin*0.025,0.052*cut,0.061),
                (ankle + shin*0.095,0.055*cut,0.066),
                (ankle + shin*0.16,0.048*cut,0.051),
                (ankle + shin*0.57 + [0,0,0.012],0.064*cut,0.071),
                (ankle + shin*0.82,0.059*cut,0.066),
                (knee - shin*0.069,0.059*cut,0.072),
                (knee,0.065*cut,0.074),
                (knee + quad*0.082,0.062*cut,0.068),
                (knee + quad*0.42 - [0,0,0.012],0.075*cut,0.087),
                (knee + quad*0.82,0.087,0.111),
                (thigh,0.084,0.10)
            ], capTop: false)
            let toe = side * (relaxed ? Float(0.029) : 0.008)
            shape(.charcoal, 8, [
                (ankle + [toe, -0.094, -0.062], 0.058, 0.136),
                (ankle + [toe, -0.074, -0.064], 0.061, 0.144)
            ])
            shape(female ? .cream : .charcoal, 8, [
                (ankle + [toe, -0.076, -0.064], 0.061, 0.142),
                (ankle + [toe, -0.048, -0.069], 0.062, 0.137),
                (ankle + [toe*0.7, -0.029, -0.051], 0.057, 0.112),
                (ankle + [toe*0.25, -0.009, -0.022], 0.052, 0.09),
                (ankle + [0, 0.03, -0.009], 0.053, 0.073)
            ])

            let root = Point(side * (shoulder-0.025), 1.394, 0.018 * swing)
            var elbow = Point(side * 0.236, 1.102, 0.032 + 0.126 * swing)
            var wrist = Point(side * 0.224, 0.863, -0.075 + 0.226 * swing)
            if greeting && side < 0 {
                elbow = [-0.404, 1.363, -0.164]
                wrist = [-0.41 + 0.068 * sin(phase * 2), 1.615, -0.221]
            } else if swimming {
                elbow = [side * 0.435, 1.306, -0.106]
                wrist = [side * 0.55, 1.387, -0.32 + 0.064 * swing]
            } else if relaxed {
                elbow = [side * 0.265, 1.122, 0.049]
                wrist = [side * 0.22, 0.921, -0.131]
            }
            let cuff = root + (elbow - root) * (female ? 0.48 : 0.72)
            let sleeve = cuff - root
            shape(shirt, 10, [
                (root - sleeve * 0.24 - Point(side*0.032,0,0), 0.032, 0.034),
                (root - sleeve * 0.13, 0.066, 0.07),
                (root + sleeve * 0.11, 0.078, 0.086),
                (root + sleeve * 0.49, 0.079, 0.082),
                (root + sleeve * 0.77, 0.068, 0.071),
                (root + sleeve * 0.91, 0.073, 0.076),
                (cuff, 0.069, 0.072)
            ], along: sleeve)
            let upper = elbow - cuff, lower = wrist - elbow
            shape(.skin, 8, [
                (cuff - upper*0.12,0.057,0.056),
                (cuff + upper*0.36,0.054,0.054),
                (elbow - upper*0.38,0.048,0.047),
                (elbow,0.043,0.044),
                (elbow + lower*0.23,0.048,0.051),
                (elbow + lower*0.53,0.041,0.039),
                (wrist - lower*0.08,0.03,0.026),
                (wrist + lower*0.04,0.031,0.03)
            ], along:upper, followCurve:true)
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
                let curl: Float = open ? 0.004 : 0.026 + 0.004*offset
                let middle = knuckle + direction*(length*0.51) + lateral*(0.19*curl)
                let tip = knuckle + direction*(length*(open ? 1 : 0.83))
                    + across*(open ? offset*0.009 : 0) + lateral*curl
                shape(.skin, 5, [(knuckle,0.01,0.011),(middle,0.009,0.009),(tip,0.006,0.007)],
                      along:tip-knuckle,followCurve:true)
            }
            let thumb = palm + (open ? across * 0.056 : Point(-side * 0.017, 0.01, -0.049))
            let base = wrist + Point(0, 0, -0.018)
            shape(.skin, 6, [(base, 0.016, 0.015), (thumb, 0.011, 0.01)], along: thumb - base)
        }
        return HomeHeadAttachment(socket:world(neck),turn:nod,scale:scale*0.01)
    }
}
