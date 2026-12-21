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
        walking: Bool, swimming: Bool, greeting: Bool, driver: CoupeDriver? = nil,
        boarding: CoupeBoarding? = nil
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
        let resting = !walking && !swimming && driver == nil
        let support: Float = female ? 1 : -1
        let sway: Float = resting ? support * 0.043 : (walking ? -0.027 * cos(phase) : 0)
        // Counterbalance the supporting hip with a small upper-body lean.
        // The relaxed torso follows the shoulders while the gaze stays forward.
        let bearing: Float = resting ? support * 0.098 : stride * 0.057
        let twist = simd_quatf(angle:bearing,axis:[0,1,0])
        var upperBody = false
        func poseRotation(_ point: Point) -> simd_quatf {
            if upperBody, let boarding { return boarding.lean }
            let t = min(1,max(0,(point.y-0.99)/0.31))
            return simd_slerp(simd_quatf(angle:0,axis:[0,1,0]),twist,t)
        }
        func world(_ point: Point) -> Point {
            if upperBody, let boarding {
                return CoupeBoarding.hip + boarding.lean.act(point - CoupeBoarding.hip)
            }
            let local = poseRotation(point).act(point)
            let lean = min(1,max(0,(point.y-1.02)/0.45))
            let offset = Point(sway * (1 - lean * 0.62),lift + sway * point.x * lean * 1.32,0)
            return (local + offset) * scale
        }

        // Cross sections run from bottom to top. Keep the same seam around each
        // joint, with a fallback axis for arms extending straight ahead.
        typealias Section = (center: Point, width: Float, depth: Float)
        // Signed offsets in metres along the radial and lengthwise axes.
        typealias Fold = (Int, Float) -> SIMD2<Float>
        func shape(_ finish: HomeFinish, _ count: Int, _ sections: [Section],
                   along axis: Point = [0, 1, 0], widthAxis: Point? = nil, capTop: Bool = true, followCurve: Bool = false,
                   tipRise: Float = 0, fold: Fold? = nil) {
            let up = simd_normalize(axis)
            let reference: Point = abs(up.z) < 0.95 ? [0, 0, 1] : [0, 1, 0]
            var tangentAxis = up
            var right = widthAxis ?? simd_normalize(simd_cross(up, reference))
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
                func clothPoint(_ row: Int, _ angle: Float, _ fold: Fold) -> Point {
                    let s = sections[row]
                    let offset = fold(row, angle)
                    let radial = right * ((s.width + offset.x) * cos(angle))
                        + back * ((s.depth + offset.x) * sin(angle))
                    return world(s.center + radial + tangentAxis * offset.y)
                }
                for i in 0..<count {
                    let angle = Float(i) * (2 * Float.pi / Float(count))
                    if let fold {
                        // Differentiate the deformed cloth, including the torso
                        // twist. Keep the same UV seam as the unstressed garment.
                        let tangent = clothPoint(index,angle+0.03,fold) - clothPoint(index,angle-0.03,fold)
                        let slope = clothPoint(min(index+1,sections.count-1),angle,fold)
                            - clothPoint(max(0,index-1),angle,fold)
                        ring.append(clothPoint(index,angle,fold))
                        normals.append(simd_normalize(simd_cross(slope,tangent)))
                        continue
                    }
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
                        if tipRise > 0 {
                            let tip = world(section.center + tangentAxis*tipRise)
                            let normal = poseRotation(section.center).act(tangentAxis)
                            smooth(finish,tip,ring[j],ring[i],normal,normals[j],normals[i])
                        } else {
                            triangle(finish, center, ring[j], ring[i])
                        }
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
            ([0, CoupeDriver.pelvisRing, 0.02], hip * 0.96, 0.108),
            ([0, 0.923, 0.015], hip, 0.117),
            ([0, 0.985, 0.004], waist * 0.97, 0.098)
        ], capTop: false)
        // A raised arm pulls its side seam upward, relaxing the folds at
        // the waist. The opposite flank compresses as the pelvis shifts.
        let reach: Float = swimming ? 0.78 : greeting ? 1 : 0
        let leftPull: Float = greeting ? 0.92 + 0.08*sin(phase*2) : 0
        let weightShift = sway / 0.043
        let chest: Float = female ? 0.138 : 0.13
        upperBody = true
        shape(shirt, 18, [
            ([0, 0.949, 0.012], hip + 0.014, 0.133),
            ([0, 0.963, 0.012], hip + 0.019, 0.138),
            ([0, 1.001, 0.004], hip - 0.004, 0.117),
            ([-0.006, 1.026, 0.006], hip + 0.003, 0.125),
            ([0.004, 1.048, 0.008], waist + 0.012, 0.106),
            ([0.006, 1.062, 0.005], waist + 0.015, 0.112),
            ([0, 1.102, 0.005], waist + 0.005, 0.108),
            ([0, 1.124, 0.004], waist, 0.103),
            ([0, 1.186, 0], waist + 0.011, 0.109),
            ([0, 1.236, -0.004], shoulder * 0.92, 0.115),
            ([0, 1.295, -0.012], shoulder * 0.96, chest),
            ([0, 1.347, -0.006], shoulder * 0.99, chest - 0.006),
            ([0, 1.405, 0], shoulder + 0.013, 0.108),
            ([0, 1.447, 0.006], shoulder * 0.87, 0.089),
            // Turn the same surface back under the imported neck. Separate
            // overlapping collar and shoulder caps made a sawtooth seam.
            ([0, 1.472, 0], 0.104, 0.083),
            ([0, 1.48, 0], 0.087, 0.077),
            ([0, 1.495, 0], 0.077, 0.073),
            ([0, 1.502, 0], 0.067, 0.065),
            ([0, 1.493, 0], 0.032, 0.032)
        ], capTop: false) { row, a in
            let side = cos(a), back = sin(a)
            let tension = swimming ? reach + 0.16*side*stride : max(0,-side)*leftPull
            let compression = (1 - tension) * (0.65 + 0.35*side*weightShift)
            let bias = 0.012*side*weightShift + 0.009*back*stride
            let diagonal = sin(2*a + Float(row)*0.61 + bearing*5)
            switch row {
            case 0...1:
                return [0.002*diagonal,0.027*tension + bias*0.4]
            case 2...7:
                let crest: Float = row.isMultiple(of:2) ? -0.004 : 0.005
                return [compression*(crest + 0.006*diagonal),0.028*tension + bias + 0.006*diagonal]
            case 8...12:
                let pleat = cos(3*a - Float(row-8)*0.83)
                return [0.006*tension*pleat + 0.003*diagonal,0.017*tension + bias*0.5]
            case 13...16:
                return [0,back * (row < 15 ? 0.012 : 0.005)]
            default: return .zero
            }
        }

        for side: Float in [-1, 1] {
            let swing = stride * side
            let rise: Float = walking || swimming ? max(0, side * cos(phase)) : 0
            let relaxed = resting && side != support
            let x = side * (walking ? 0.071 : relaxed ? 0.13 : 0.094)
            upperBody = false
            let leg = boarding?.legs[side < 0 ? 0 : 1]
            let arm = driver?.arms[side < 0 ? 0 : 1]
            let knee = arm != nil ? (leg?.knee ?? Point(side * 0.114, 0.951, -0.335)) : Point(x - sway * 0.5, 0.5 + 0.062 * rise,
                             relaxed ? -0.112 : -0.036 - 0.15 * swing - 0.073 * rise)
            let ankle = arm != nil ? (leg?.ankle ?? Point(side * 0.102, 0.753, -0.48)) : Point(x - sway, 0.094 + 0.135 * rise - lift * (swimming ? 0 : 1),
                              relaxed ? -0.098 : -0.292 * swing)
            // One continuous trouser leg. Keep a bent-knee silhouette with
            // the crease in front and the calf fullness behind the shin.
            let thigh = Point(side * 0.087,0.924,0.009-0.026*swing)
            let shin = knee - ankle
            let quad = thigh - knee
            // Leave room for the inside of the knee as the shin folds under
            // the thigh. Blend back to the seated cross sections at the rim.
            let flex = boarding.map { sin(Float.pi * Float($0.tick) / Float(CoupeBoarding.bend)) } ?? 0
            let cut: Float = female ? 0.91 : 1
            shape(.denim, 10, [
                (ankle + shin*0.025,0.052*cut,0.061),
                (ankle + shin*0.095,0.055*cut,0.066),
                (ankle + shin*0.16,0.048*cut,0.051),
                (ankle + shin*0.57 + [0,0,0.012],0.064*cut,0.071),
                (ankle + shin*(0.82 - 0.13*flex),0.059*cut,0.066),
                (knee - shin*(0.069 + 0.112*flex),0.059*cut,0.072),
                (knee,0.065*cut,0.074),
                (knee + quad*(0.082 + 0.115*flex),0.062*cut,0.068),
                (knee + quad*0.42 - [0,0,0.012],0.075*cut,0.087),
                (knee + quad*0.82,0.087,0.111),
                (thigh,0.084,0.10)
            ], capTop: false, followCurve: arm != nil)
            let toe = side * (relaxed ? Float(0.029) : 0.008)
            shape(.charcoal, 8, [
                (ankle + [toe, -CoupeDriver.soleDepth, -0.062], 0.058, 0.136),
                (ankle + [toe, -0.074, -0.064], 0.061, 0.144)
            ])
            shape(female ? .cream : .charcoal, 8, [
                (ankle + [toe, -0.076, -0.064], 0.061, 0.142),
                (ankle + [toe, -0.048, -0.069], 0.062, 0.137),
                (ankle + [toe*0.7, -0.029, -0.051], 0.057, 0.112),
                (ankle + [toe*0.25, -0.009, -0.022], 0.052, 0.09),
                (ankle + [0, 0.03, -0.009], 0.053, 0.073)
            ])

            upperBody = true
            let root = Point(side * (shoulder-0.025), 1.394, 0.018 * swing)
            var elbow = Point(side * 0.236, 1.102, 0.032 + 0.126 * swing)
            var wrist = Point(side * 0.224, 0.863, -0.075 + 0.226 * swing)
            if let arm {
                if let boarding {
                    let reach = boarding.hands
                    elbow += (arm.elbow - elbow)*reach
                    wrist += (arm.wrist - wrist)*reach
                } else {
                    elbow = arm.elbow
                    wrist = arm.wrist
                }
            } else if greeting && side < 0 {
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
            let raised: Float = swimming ? reach : side < 0 ? leftPull : 0
            shape(shirt, 12, [
                (root - sleeve * 0.24 - Point(side*0.032,0,0), 0.024, 0.039),
                (root - sleeve * 0.13, 0.057, 0.068),
                (root + sleeve * 0.11, 0.078, 0.086),
                (root + sleeve * 0.39, 0.077, 0.081),
                (root + sleeve * 0.57, 0.071, 0.076),
                (root + sleeve * 0.67, 0.074, 0.079),
                (root + sleeve * 0.79, 0.067, 0.071),
                (root + sleeve * 0.91, 0.069, 0.072),
                (cuff, 0.067, 0.07)
            ], along: sleeve) { row, a in
                guard (2...6).contains(row) else { return .zero }
                let crease = sin(3*a + side*Float(row) + swing)
                let tension = 0.003 + 0.004*raised + 0.002*abs(swing)
                return [crease*tension,0.006*crease - 0.004*raised]
            }
            let upper = elbow - cuff, lower = wrist - elbow
            let open = greeting && side < 0
            // Ease the bend around the elbow. Keep the wrist join inside
            // the watch band on the raised arm.
            // Measure the tight turn from the joint, independent of sleeve
            // length. Otherwise the short sleeve folds the inner elbow over.
            let elbowSpan = open ? (elbow - root)*0.28 : upper
            let bend = open ? (lower - elbowSpan)*0.077 : .zero
            shape(.skin, open ? 10 : 8, [
                (cuff - upper*0.12,0.057,0.056),
                (elbow - elbowSpan*0.73,0.054,0.054),
                (elbow - elbowSpan*0.46,0.049,0.049),
                (elbow + bend,0.043,0.044),
                (elbow + lower*0.19,0.046,0.048),
                (elbow + lower*0.37,0.047,0.046),
                (elbow + lower*0.58,0.039,0.038),
                (wrist - lower*0.17,0.032,0.029),
                (wrist + lower*(open ? -0.128 : 0.04),0.03,0.026)
            ], along:upper, followCurve:true)
            if side < 0 {
                let forearm = wrist - elbow
                shape(.charcoal, 8, [
                    (wrist - forearm * 0.19, 0.039, 0.041),
                    (wrist - forearm * 0.11, 0.037, 0.039)
                ], along: forearm)
            }
            if let arm, boarding == nil {
                // Seated pose has identity torso twist and unit scale.
                typealias Palm = CoupeDriver.Palm
                let palm = arm.palm.center, n = CoupeDriver.Arm.normal
                shape(.skin, Palm.sides, [(wrist - lower*0.07,0.027,0.024),
                    (wrist,0.03,0.024), (palm,Palm.width,Palm.depth),
                    (arm.palm.end,Palm.width,Palm.depth)], along: n, widthAxis: arm.palm.tangent)
                for digit in arm.digits {
                    digit.triangles { a,b,c in
                        smooth(.skin, a.point, b.point, c.point, a.normal, b.normal, c.normal)
                    }
                }
                let thumb = arm.digits[4].base.point
                shape(.skin, 8, [(palm,0.017,0.016), ((palm+thumb)*0.5 - n*0.008,0.014,0.013),
                      (thumb,0.010,0.010)], along:thumb-palm)
                continue
            }
            let direction = simd_normalize(lower)
            let across = simd_normalize(simd_cross(direction, open ? Point(0,0,1) : Point(side,0,0)))
            let lateral = simd_normalize(simd_cross(direction,across))
            let palm = wrist + direction * 0.084
            if open {
                // Rounded heel, thenar pad and knuckle ridge. The rolled
                // edge turns under all four finger roots, hiding the cap.
                shape(.skin, 10, [
                    (wrist - lower*0.15,0.031,0.028),
                    (wrist,0.028,0.023),
                    (wrist + direction*0.024 + across*0.004,0.036,0.024),
                    (palm - direction*0.022,0.041,0.018),
                    (palm - direction*0.004,0.038,0.015),
                    (palm + direction*0.003,0.027,0.009)
                ], along:direction)
            } else {
                shape(.skin, 6, [
                    (wrist,0.03,0.028),
                    (wrist + direction*0.04,0.025,0.038),
                    (palm - direction*0.011,0.02,0.039),
                    (palm,0.014,0.03)
                ], along:direction)
            }
            for digit in 0..<4 {
                // The little finger sits lower and fans farther outward.
                let offset = Float(digit)-1.5
                let baseHeight: Float = open ? [0.016,0.009,0.006,0.01][digit] : 0.008
                let knuckle = palm + across*(offset*0.017) - direction*baseHeight
                let length: Float = open ? [0.063,0.078,0.086,0.078][digit] : [0.074,0.084,0.079,0.062][digit]
                let curl: Float = open ? [0.028,0.023,0.014,0.009][digit] : 0.026 + 0.004*offset
                let spread: Float = open ? [-0.014,-0.006,0.002,0.013][digit] : 0
                // Flexion shortens the projected length, especially on the ulnar side.
                let run = open ? sqrt(length*length - curl*curl - spread*spread) : length*0.83
                let reach = direction*run + across*spread
                let tip = knuckle + reach + lateral*curl
                let radius: Float = digit == 0 ? 0.0083 : 0.0096
                var finger: [Section] = [
                    (knuckle,radius,radius*1.06),
                    (knuckle + reach*0.46 + lateral*(0.18*curl),radius*0.94,radius*0.97)
                ]
                if open {
                    finger.append((knuckle + reach*0.73 + lateral*(0.52*curl),radius*0.78,radius*0.79))
                }
                let distal = simd_normalize(reach + lateral*(1.6*curl))
                finger.append((tip-distal*0.008,radius*0.74,radius*0.78))
                finger.append((tip,radius*0.55,radius*0.58))
                shape(.skin, open ? 7 : 5, finger,along:tip-knuckle,followCurve:true,tipRise:0.0025)
            }
            if open {
                let base = wrist + direction*0.022 + across*0.015 + lateral*0.004
                let joint = wrist + direction*0.056 + across*0.047 + lateral*0.014
                let tip = wrist + direction*0.091 + across*0.07 + lateral*0.022
                shape(.skin, 8, [
                    (base,0.015,0.015),
                    (base + (joint-base)*0.44,0.019,0.018),
                    (joint,0.013,0.013),
                    (joint + (tip-joint)*0.57,0.011,0.011),
                    (tip-simd_normalize(tip-joint)*0.009,0.009,0.009),
                    (tip,0.006,0.006)
                ], along:joint-base, followCurve:true,tipRise:0.003)
            } else {
                let thumb = palm + Point(-side * 0.017, 0.01, -0.049)
                let base = wrist + Point(0, 0, -0.018)
                shape(.skin, 6, [
                    (base,0.016,0.015),
                    (base + (thumb-base)*0.48,0.014,0.014),
                    (thumb-simd_normalize(thumb-base)*0.009,0.01,0.01),
                    (thumb,0.006,0.006)
                ], along:thumb-base, followCurve:true,tipRise:0.003)
            }
        }
        return HomeHeadAttachment(socket:world(neck),turn:nod,scale:scale*0.01)
    }
}
