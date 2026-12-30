import AegisCore
import AegisMetal
import simd

/// Low-dimensional secondary movement on two pinned surfaces. The view
/// affects forcing cadence only. The body clock and contact fit never wait.
struct RigSecondary {
    enum Joint: Int, CaseIterable {
        case fringe = 22, flap
        var parent: RigMotion.Bone { self == .fringe ? .head : .chest }
    }
    private var hair = DampedResponse3()
    private var cloth = DampedResponse3()
    private var carrier = DampedResponse3()
    private var previousHeight: Float?
    private(set) var clothContacts = 0
    private(set) var hairContacts = 0
    private var hairGoal = SIMD3<Float>.zero
    private var clothGoal = SIMD3<Float>.zero
    private var cadence: SecondaryMotionCadence
    var reduced: Bool { cadence.reduced }
    private(set) var changes = 0
    private(set) var updates = 0
    let fixed: Bool

    init(fixed: Bool) throws {
        guard let cadence = SecondaryMotionCadence(fullMetres: 3.35, reducedMetres: 3.45, reducedStride: 2)
        else { throw RenderError.resources }
        self.cadence = cadence
        self.fixed = fixed
    }

    mutating func step(sampleTime: Float, heading: Float, travel: Float, height: Float, speed: Float,
                       yawRate: Float, seconds: Float) throws {
        // Fixed camera crosses the threshold. The two tracking cameras
        // always remain within the near band.
        let eye = RigPlayback.courseEye(fixed: fixed, travel: travel, elevation: height)
        let distance = simd_distance(eye, [0, 1 + height, travel])
        let wasReduced = reduced
        guard let refresh = cadence.advance(distanceMetres: distance) else { throw RenderError.resources }
        if wasReduced != reduced { changes += 1 }
        // Track body velocity at the simulation rate even when the distant
        // surface skips a forcing update. A stop leaves a signed inertial tail.
        guard seconds > 0 else { throw RenderError.resources }
        let lift = (height - (previousHeight ?? height)) / seconds
        previousHeight = height
        let velocity = simd_clamp(SIMD3<Float>(yawRate/2.2, lift/0.75, speed/0.675),
                                  SIMD3(repeating: -1), SIMD3(repeating: 1))
        guard carrier.advance(toward: velocity, angularFrequency: 16, seconds: seconds)
        else { throw RenderError.resources }
        if refresh {
            let lag = simd_clamp(velocity - carrier.value, SIMD3(repeating: -1), SIMD3(repeating: 1))
            // Quadratic air load opens the panels outwards. Limit recoil
            // towards the body and keep the two authored root rows pinned.
            let pressure = min(1, velocity.z * velocity.z + 0.5 * velocity.x * velocity.x)
            hairGoal = [-0.003 * velocity.x - 0.0015 * lag.x, -0.002 * lag.y,
                        max(0, 0.0035 * pressure + 0.0015 * lag.z)]
            clothGoal = [-0.002 * velocity.x - 0.001 * lag.x, -0.003 * lag.y,
                         max(0, 0.009 * pressure + 0.003 * lag.z)]
            // A smooth world-X gust after the quarter turn reverses at tick
            // 400. Rotate into the carrier frame before evaluating pressure.
            let phase = min(1, max(0, (sampleTime - 336) / 128))
            let wind = -sin(2 * Float.pi * phase)
            let load = wind * abs(wind)
            let pressureVector = SIMD3<Float>(cos(heading), 0, sin(heading)) * load
            hairGoal += pressureVector * 0.005
            clothGoal += pressureVector * 0.010
            updates += 1
        }
        guard hair.advance(toward: hairGoal, angularFrequency: 28, seconds: seconds),
              cloth.advance(toward: clothGoal, angularFrequency: 19, seconds: seconds),
              let brow = hair.resolveFrontContact(minimumZ: -0.001),
              let chest = cloth.resolveFrontContact(minimumZ: -0.0015),
              simd_length(hair.value) <= 0.008, simd_length(cloth.value) <= 0.015
        else { throw RenderError.badCommand("Secondary displacement outside authored envelope") }
        if chest { clothContacts += 1 }
        if brow { hairContacts += 1 }
    }

    func apply(to locals: inout [Skeleton.Transform]) throws {
        guard let fringe = Skeleton.Transform(translation: hair.value),
              let flap = Skeleton.Transform(translation: cloth.value) else { throw RenderError.resources }
        locals[Joint.fringe.rawValue] = fringe
        locals[Joint.flap.rawValue] = flap
    }
}
