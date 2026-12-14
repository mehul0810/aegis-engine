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
    private var hairGoal = SIMD3<Float>.zero
    private var clothGoal = SIMD3<Float>.zero
    private(set) var reduced = false
    private(set) var updates = 0
    let fixed: Bool

    init(fixed: Bool) { self.fixed = fixed }

    mutating func step(tick: Int, travel: Float, height: Float, speed: Float,
                       yawRate: Float, seconds: Float) throws {
        // Fixed camera crosses the threshold. The two tracking cameras
        // always remain within the near band.
        let distance = simd_length(SIMD3<Float>(3.1, 0.47-height, 2.32-travel))
        let wasReduced = reduced
        reduced = fixed && distance > (reduced ? 3.35 : 3.45)
        if !reduced || !wasReduced || tick.isMultiple(of: 2) {
            let movement = min(1, abs(speed)/0.675)
            let turn = min(1, abs(yawRate)/2.2)
            let amplitude = max(movement,turn)
            let sway = sin(Float(tick)*(.pi/16))
            hairGoal = [-0.004*turn, 0.001*amplitude*sway, 0.004*amplitude]
            clothGoal = [0, 0.002*movement*sway, amplitude*(0.009+0.003*sway)]
            updates += 1
        }
        guard hair.advance(toward: hairGoal, angularFrequency: 28, seconds: seconds),
              cloth.advance(toward: clothGoal, angularFrequency: 19, seconds: seconds),
              simd_length(hair.value) <= 0.008, simd_length(cloth.value) <= 0.015
        else { throw RenderError.badCommand("Secondary displacement outside authored envelope") }
    }

    func apply(to locals: inout [Skeleton.Transform]) throws {
        guard let fringe = Skeleton.Transform(translation: hair.value),
              let flap = Skeleton.Transform(translation: cloth.value) else { throw RenderError.resources }
        locals[Joint.fringe.rawValue] = fringe
        locals[Joint.flap.rawValue] = flap
    }
}
