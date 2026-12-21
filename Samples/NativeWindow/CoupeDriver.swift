import AegisCore
import simd

/// Fixed controls and anthropometry for the residential coupe, in metres.
struct CoupeDriver {
    typealias Point = SIMD3<Float>
    static let hub = Point(-0.37, 0.778, 0.238)
    static let axis = Point(0, -0.28, 0.96)
    static let radius: Float = 0.167
    static let origin = Point(-0.37, -0.409, -0.21)
    static let facing = simd_quatf(angle: .pi, axis: [0, 1, 0])
    static let stops = -6...6
    let rotation: simd_quatf
    let arms: [Arm]

    /// Express the contact frame in the figure's forward (-Z) coordinates.
    struct Arm {
        let shoulder, elbow, wrist, rim, radial, tangent: Point
        static let normal = CoupeDriver.facing.inverse.act(CoupeDriver.axis)

        init?(side: Float, radial: Point, rim: Point) {
            let shoulder = Point(side * 0.177, 1.394, 0)
            let upper = shoulder + Point(0, -0.30, 0)
            let target = rim - Self.normal * 0.095 + radial * 0.01
            guard let reach = TwoBoneReach.solve(root: shoulder, joint: upper, tip: upper + Point(0, 0, -0.26),
                target: target, bendDirection: [side * 0.45, -1, 0]),
                simd_distance(reach.tip, target) <= 0.001 else { return nil }
            self.shoulder = shoulder
            self.elbow = reach.joint
            self.wrist = reach.tip
            self.rim = rim
            self.radial = radial
            tangent = simd_cross(Self.normal, radial)
        }
    }

    init?(stop: Int) {
        guard Self.stops.contains(stop) else { return nil }
        let turn = simd_quatf(angle: -Float(stop) * 0.1, axis: Self.axis)
        rotation = turn
        var pair = [Arm]()
        for side: Float in [-1, 1] {
            let radial = turn.act([-side, 0, 0])
            let contact = Self.hub + radial * Self.radius
            guard let arm = Arm(side: side, radial: Self.facing.inverse.act(radial),
                                rim: Self.facing.inverse.act(contact - Self.origin)) else { return nil }
            pair.append(arm)
        }
        arms = pair
    }

    static func verify() throws {
        var previous: CoupeDriver?
        var worst: Float = 0
        for stop in stops {
            guard let pose = CoupeDriver(stop: stop) else { throw InteractionSimulation.Failure.invalidFixture }
            for (index, arm) in pose.arms.enumerated() {
                // Reconstruct a point on the rim from the solved wrist, without
                // using the target position to compute the measured contact.
                let pad = arm.wrist + Arm.normal * 0.095 - arm.radial * 0.01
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
            previous = pose
        }
        guard Arm(side: 1, radial: [1, 0, 0], rim: [0, 0, -4]) == nil,
              CoupeDriver(stop: 7) == nil else { throw InteractionSimulation.Failure.verificationFailed }
        print("Coupe grip stops", stops.count, "max_anchor_error_m", worst)
    }
}
