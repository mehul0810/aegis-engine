import AegisCore
import simd

extension CoupeDriver {
    /// The last two palm rings form an elliptical prism spanning the knuckles.
    struct Palm {
        static let width: Float = 0.039, depth: Float = 0.015, length: Float = 0.015
        static let sides = 12
        let center, tangent, radial: Point
        var end: Point { center + Arm.normal * Self.length }

        func contains(_ point: Point) -> Bool {
            let delta = point - center
            let along = simd_dot(delta, Arm.normal)
            let x = simd_dot(delta, tangent) / Self.width
            let y = simd_dot(delta, radial) / Self.depth
            // Stay inside the inscribed polygon with at least 1 mm to each cap.
            let bound = cos(Float.pi / Float(Self.sides))
            return along >= 0.001 && along <= Self.length - 0.001 && x*x + y*y < bound*bound
        }
    }

    /// Original fixture dimensions. Finger ordering runs from index to little
    /// finger. The thumb follows the inside of the rim in the opposite direction.
    struct Digit {
        struct Vertex {
            let point, normal: Point
        }
        let rows: [[Vertex]]
        let base, tip: Vertex

        init?(surface: RingContactSurface, center: Point, side: Float, index: Int, opening: Float, relax: Float) {
            guard (0...4).contains(index) else { return nil }
            let thumb = index == 4
            let offset: Float = thumb ? 0.042 : 0.027 - Float(index) * 0.018
            let length: Float = thumb ? -1.35 : [3.56, 3.70, 3.58, 3.24][index]
            let start: Float = thumb ? -1.72 : -1.22
            let sections = thumb ? 5 : 12
            let lead: Float = thumb ? -0.3 : (1.5 - Float(index)) * 0.22
            let progress = opening + lead * opening * (1-opening)
            let end = start + length
            let boundary = end + ((thumb ? -1.85 : -0.58) - end) * progress
            var rings = [[Vertex]]()
            var centers = [Point]()
            for i in 0...sections {
                let fraction = Float(i) / Float(sections)
                let angle = start + fraction * length
                let width: Float = (thumb ? 0.010 : 0.008) - 0.0015 * fraction
                let departure = thumb ? max(angle, boundary) : min(angle, boundary)
                guard let pad = surface.unwrappedPad(arcMeters: -side * offset, sectionRadians: angle,
                    radius: width, releaseAt: departure) else { return nil }
                var origin = center + pad.position
                var outward = pad.normal
                // Bend the free length into a circular arc, preserving its
                // length and initial tangent. The little finger curls most.
                if !thumb, relax > 0, angle > departure {
                    let free = (angle - departure) * (surface.tubeRadius + width)
                    let bend = free * (6 + 4*Float(index)) * relax
                    let along = simd_cross(pad.normal, pad.tangent)
                    let half = bend * 0.5
                    let chord = free * sin(half) / half
                    origin += along * (chord*cos(half) - free) - pad.normal * (chord*sin(half))
                    outward = pad.normal*cos(bend) + along*sin(bend)
                }
                centers.append(origin)
                var ring = [Vertex]()
                for j in 0..<8 {
                    let phase = Float(j) * (.pi / 4)
                    let across = pad.tangent * (thumb ? -sin(phase) : sin(phase))
                    let normal = outward * cos(phase) + across
                    ring.append(Vertex(point: origin + normal * width, normal: normal))
                }
                rings.append(ring)
            }
            rows = rings
            base = Vertex(point: centers[0], normal: simd_normalize(centers[0] - centers[1]))
            tip = Vertex(point: centers[sections], normal: simd_normalize(centers[sections] - centers[sections-1]))
        }

        func minimumGap(_ local: (Point) -> Point) -> Float {
            var minimum = Float.infinity
            func sample(_ p: Point) {
                let axial = simd_dot(p, CoupeDriver.axis)
                let distance = simd_length(p - CoupeDriver.axis * axial) - CoupeDriver.radius
                let separation = hypot(distance, axial) - CoupeDriver.tubeRadius
                minimum = separation.isFinite ? min(minimum, separation) : -.infinity
            }
            triangles { a,b,c in
                let x = local(a.point), y = local(b.point), z = local(c.point)
                sample(x); sample(y); sample(z)
                sample((x+y)*0.5); sample((y+z)*0.5); sample((z+x)*0.5)
                sample((x+y+z)/3)
            }
            return minimum
        }

        // One triangle stream for the renderer and the contact check.
        func triangles(_ emit: (Vertex, Vertex, Vertex) -> Void) {
            for i in 1..<rows.count {
                let a = rows[i-1], b = rows[i]
                for j in a.indices {
                    let k = (j+1) % a.count
                    emit(a[j], a[k], b[k])
                    emit(a[j], b[k], b[j])
                    if i == 1 {
                        emit(base, a[k], a[j])
                    }
                    if i == rows.count-1 {
                        emit(tip, b[j], b[k])
                    }
                }
            }
        }
    }
}

extension CoupeDriver {
    /// Evaluate the emitted facets in the unturned wheel frame. Distances
    /// reference the intended circular tube, independent of the contact API.
    func checkDigits(neutral: CoupeDriver, offset: Point = .zero) throws -> (gap: Float, drift: Float) {
        var worst: Float = 0, drift: Float = 0
        for (hand, arm) in arms.enumerated() {
            let sign: Float = hand == 0 ? 1 : -1
            let radial = Point(sign, 0, 0)
            let up = simd_cross(Self.axis, Point(1,0,0))
            guard arm.digits.count == 5 else { throw InteractionSimulation.Failure.invalidFixture }
            for (i, digit) in arm.digits.enumerated() {
                func local(_ p: Point) -> Point {
                    rotation.inverse.act(offset + Self.origin + Self.facing.act(p) - Self.hub)
                }
                let start = local(digit.base.point), tip = local(digit.tip.point)
                let farSide = simd_dot(tip, Self.axis)
                if i == 4 {
                    guard simd_dot(tip, radial) < Self.radius - 0.020,
                          simd_dot(tip, up) > 0.030 else { throw InteractionSimulation.Failure.verificationFailed }
                } else {
                    guard simd_dot(start, Self.axis) < -0.020, farSide > 0.014,
                          simd_dot(local(digit.rows[4][0].point), radial) > Self.radius + 0.020
                    else { throw InteractionSimulation.Failure.verificationFailed }
                }
                if i != 4 {
                    guard arm.palm.contains(digit.base.point),
                          !arm.palm.contains(digit.base.point + arm.palm.tangent * 0.1)
                    else { throw InteractionSimulation.Failure.verificationFailed }
                }
                let reference = neutral.arms[hand].digits[i]
                let minimum = digit.minimumGap(local)
                for (row, rest) in zip(digit.rows, reference.rows) {
                    for (v, original) in zip(row, rest) {
                        let target = Self.origin + Self.facing.act(original.point) - Self.hub
                        drift = max(drift, simd_distance(local(v.point), target))
                    }
                }
                worst = max(worst, abs(minimum))
            }
        }
        guard worst <= 0.001, drift <= 0.001 else { throw InteractionSimulation.Failure.verificationFailed }
        return (worst, drift)
    }

    static func verifyRelease(_ neutral: CoupeDriver) throws {
        var prior = neutral
        var step: Float = 0, clearance = Float.infinity, minimum = Float.infinity
        for tick in 1...releaseTicks {
            guard let pose = CoupeDriver(stop: 0, release: tick) else { throw InteractionSimulation.Failure.invalidFixture }
            clearance = .infinity
            for (hand, last) in zip(pose.arms, prior.arms) {
                guard simd_distance(hand.wrist, last.wrist) <= 0.015,
                      simd_distance(hand.elbow, last.elbow) <= 0.025 else {
                    throw InteractionSimulation.Failure.verificationFailed
                }
                for (i, digit) in hand.digits.enumerated() {
                    let gap = digit.minimumGap { origin + facing.act($0) - hub }
                    clearance = min(clearance, gap)
                    if i < 4, !hand.palm.contains(digit.base.point) {
                        throw InteractionSimulation.Failure.verificationFailed
                    }
                    for (row, old) in zip(digit.rows, last.digits[i].rows) {
                        for (v, p) in zip(row, old) { step = max(step, simd_distance(v.point, p.point)) }
                    }
                }
            }
            minimum = min(minimum, clearance)
            prior = pose
        }
        print("Wheel release", releaseTicks, "step_m", step, "minimum_m", minimum, "clearance_m", clearance)
        guard step <= 0.025, minimum >= -0.001, clearance >= 0.030,
              CoupeDriver(stop: 1, release: 1) == nil, CoupeDriver(stop: 0, release: releaseTicks+1) == nil
        else { throw InteractionSimulation.Failure.verificationFailed }
    }
}
