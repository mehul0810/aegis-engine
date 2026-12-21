import AegisCore
import simd

/// Fixed controls and anthropometry for the residential coupe, in metres.
struct CoupeDriver {
    typealias Point = SIMD3<Float>
    static let hub = Point(-0.37, 0.778, 0.238)
    static let axis = Point(0, -0.28, 0.96)
    static let radius: Float = 0.167
    static let tubeRadius: Float = 0.018
    static let cushionCenter = Point(-0.37,0.402,-0.132)
    static let cushionSize = Point(0.524,0.14,0.52)
    static let cushionTaper: Float = 0.86
    static let pelvisRing: Float = 0.881
    static let soleDepth: Float = 0.094
    static let origin = Point(-0.37, -0.409, -0.21)
    static let facing = simd_quatf(angle: .pi, axis: [0, 1, 0])
    static let stops = -6...6
    static let openingTicks = 18
    static let releaseTicks = openingTicks + 12
    let rotation: simd_quatf
    let arms: [Arm]

    /// Express the contact frame in the figure's forward (-Z) coordinates.
    struct Arm {
        let shoulder, elbow, wrist: Point
        let palm: Palm
        let digits: [Digit]
        static let normal = CoupeDriver.facing.inverse.act(CoupeDriver.axis)

        init?(side: Float, radial: Point, rim: Point, opening: Float = 0, withdrawal: Point = .zero) {
            let shoulder = Point(side * 0.177, 1.394, 0)
            let upper = shoulder + Point(0, -0.30, 0)
            let target = rim - Self.normal * 0.095 + radial * 0.01
            guard let reach = TwoBoneReach.solve(root: shoulder, joint: upper, tip: upper + Point(0, 0, -0.26),
                target: target, bendDirection: [side * 0.45, -1, 0]),
                simd_distance(reach.tip, target) <= 0.001 else { return nil }
            self.shoulder = shoulder
            self.elbow = reach.joint
            self.wrist = reach.tip
            palm = Palm(center: rim - Self.normal * 0.036 + radial * 0.009,
                        tangent: simd_cross(Self.normal, radial), radial: radial)
            guard let surface = RingContactSurface(radius: CoupeDriver.radius, tubeRadius: CoupeDriver.tubeRadius,
                axis: Self.normal, radialReference: radial) else { return nil }
            let center = CoupeDriver.facing.inverse.act(CoupeDriver.hub - CoupeDriver.origin) + withdrawal
            // Let the distal links relax only after the hand has pulled back.
            let t = min(1, max(0, (simd_length(withdrawal) - 0.045) / 0.060))
            let relax = t*t*(3-2*t)
            var fingers = [Digit]()
            for index in 0..<5 {
                guard let digit = Digit(surface: surface, center: center, side: side, index: index,
                                        opening: opening, relax: relax) else { return nil }
                fingers.append(digit)
            }
            digits = fingers
        }
    }

    init?(stop: Int, release: Int = 0) {
        guard Self.stops.contains(stop), (0...Self.releaseTicks).contains(release),
              release == 0 || stop == 0 else { return nil }
        func ease(_ ticks: Int, _ duration: Int) -> Float {
            let t = Float(min(duration, max(0, ticks))) / Float(duration)
            return t*t*(3-2*t)
        }
        let opening = ease(release, Self.openingTicks)
        let travel = ease(release - Self.openingTicks, Self.releaseTicks - Self.openingTicks)
        let withdrawal = Arm.normal * (-0.105 * travel)
        let turn = simd_quatf(angle: -Float(stop) * 0.1, axis: Self.axis)
        rotation = turn
        var pair = [Arm]()
        for side: Float in [-1, 1] {
            let radial = turn.act([-side, 0, 0])
            let contact = Self.hub + radial * Self.radius
            guard let arm = Arm(side: side, radial: Self.facing.inverse.act(radial),
                                rim: Self.facing.inverse.act(contact - Self.origin) + withdrawal,
                                opening: opening, withdrawal: withdrawal) else { return nil }
            pair.append(arm)
        }
        arms = pair
    }

    static func verify() throws {
        guard let neutral = CoupeDriver(stop: 0) else { throw InteractionSimulation.Failure.invalidFixture }
        guard (try? neutral.checkDigits(neutral: neutral, offset: [0.005, 0, 0])) == nil else {
            throw InteractionSimulation.Failure.verificationFailed
        }
        try verifyRelease(neutral)
        var gap: Float = 0, drift: Float = 0
        var previous: CoupeDriver?
        var worst: Float = 0
        for stop in stops {
            guard let pose = CoupeDriver(stop: stop) else { throw InteractionSimulation.Failure.invalidFixture }
            for (index, arm) in pose.arms.enumerated() {
                // Reconstruct a point on the rim from the solved wrist, without
                // using the target position to compute the measured contact.
                let pad = arm.wrist + Arm.normal * 0.095 - arm.palm.radial * 0.01
                let local = pose.rotation.inverse.act(origin + facing.act(pad) - hub)
                let error = simd_distance(local, [index == 0 ? radius : -radius, 0, 0])
                guard error <= 0.001, abs(simd_distance(arm.shoulder, arm.elbow) - 0.30) <= 0.001,
                      abs(simd_distance(arm.elbow, arm.wrist) - 0.26) <= 0.001 else {
                    throw InteractionSimulation.Failure.verificationFailed
                }
                worst = max(error, worst)
                if let prior = previous?.arms[index] {
                    guard simd_distance(arm.wrist, prior.wrist) <= 0.025,
                          simd_distance(arm.elbow, prior.elbow) <= 0.04 else {
                        throw InteractionSimulation.Failure.verificationFailed
                    }
                }
            }
            let result = try pose.checkDigits(neutral: neutral)
            gap = max(gap, result.gap)
            drift = max(drift, result.drift)
            previous = pose
        }
        guard Arm(side: 1, radial: [1, 0, 0], rim: [0, 0, -4]) == nil,
              CoupeDriver(stop: 7) == nil else { throw InteractionSimulation.Failure.verificationFailed }
        print("Coupe digits", stops.count * 10, "max_contact_error_m", gap, "max_drift_m", drift)
        print("Coupe grip stops", stops.count, "max_anchor_error_m", worst)
    }
}
