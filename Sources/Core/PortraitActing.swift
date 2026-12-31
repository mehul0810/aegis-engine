import simd

/// Layers gaze, blinks, breathing and listening responses on an authored
/// face at fixed simulation ticks. The authored sample may be taken from
/// the PCM cursor. This driver never advances or seeks the audio clock.
public struct PortraitActing: Sendable {
    public enum Blinks: Sendable {
        case authored
        case responsive
    }

    /// Both paths constrain the commanded eyeline in head space. The eased
    /// path also carries eye velocity across brief target interruptions.
    public enum GazeResponse: Sendable {
        case speedLimited
        case eased
    }

    public struct Frame: Equatable, Sendable {
        public let expression: PortraitExpression
        /// Additive local yaw and pitch in radians. Apply once per chain.
        public let head, torso: SIMD2<Float>
        /// Normalized excursions in [-1, 1]. Use caller-calibrated amplitudes.
        public let breath, weightShift: Float
    }

    private let actor: UInt64
    private let rate: Int
    private let blinks: Blinks
    private let dt, phase: Float
    private var lastTick, target: UInt64?
    private var sequence: UInt64
    private var breathing: Float
    private var sway: Float
    private var gaze = SIMD2<Float>.zero
    private var eyeResponse: DampedResponse3?
    private var head = SIMD2<Float>.zero
    private var torso = SIMD2<Float>.zero
    private var offset = SIMD2<Float>.zero
    private var dartDelay: Float = 0
    private var blinkAge: Float = 2
    private var blinkDelay: Float
    private var fixation: Float = 0
    private var wasSpeaking = false
    private var startle: Float = 0
    private var pupil: Float = 0.4
    private var focus: Float = 3

    public init?(actorID: UInt64, ticksPerSecond: Int, blinks: Blinks = .responsive) {
        self.init(actorID: actorID, ticksPerSecond: ticksPerSecond, blinks: blinks,
                  gazeResponse: .speedLimited)
    }

    public init?(actorID: UInt64, ticksPerSecond: Int, blinks: Blinks = .responsive,
                 gazeResponse: GazeResponse) {
        guard actorID != 0, (24...120).contains(ticksPerSecond) else { return nil }
        eyeResponse = gazeResponse == .eased ? DampedResponse3() : nil
        actor = actorID
        rate = ticksPerSecond
        self.blinks = blinks
        dt = 1 / Float(ticksPerSecond)
        sequence = actorID
        phase = Float((actorID &* 97) % 257) / 257
        breathing = phase
        sway = 1-phase
        blinkDelay = 1.4 + phase*2.5
    }

    /// Equilibrium pupil drive for a fixed light field, without startle.
    /// Input and output are normalized artistic controls, not physical units.
    public static func restingPupil(illumination: Float) -> Float? {
        guard (0...1).contains(illumination) else { return nil }
        return 0.88 - 0.72*illumination
    }

    public mutating func reset() {
        self = PortraitActing(actorID: actor, ticksPerSecond: rate, blinks: blinks,
                              gazeResponse: eyeResponse == nil ? .speedLimited : .eased)!
    }

    /// The caller resolves one target with ConversationAttention. Pass
    /// nil to ease back to the authored eyeline and rest head and torso.
    /// A suppressed speech track leaves
    /// smiles, eyelids and the speaker's attention history intact.
    public mutating func advance(tick: UInt64, authored: FacialPerformance.Sample,
                                 attention: ConversationAttention.Sample? = nil,
                                 focusMetres: Float, speaking: Bool,
                                 illumination: Float, effort: Float = 0,
                                 surprise: Float = 0, rain: Float = 0) -> Frame? {
        guard (0.24...100).contains(focusMetres),
              let resting = Self.restingPupil(illumination: illumination),
              (0...1).contains(effort), (0...1).contains(surprise), (0...1).contains(rain)
        else { return nil }
        if let lastTick {
            guard tick > lastTick, tick-lastTick == 1 else { return nil }
        }
        let changed = lastTick != nil && target != attention?.targetID
        let startled = surprise > 0.6 && startle < 0.25
        startle = max(surprise, startle * expf(-6 * dt))
        let pausing = wasSpeaking && !speaking
        wasSpeaking = speaking
        target = attention?.targetID
        lastTick = tick
        fixation = changed ? 0 : fixation + dt

        // Breathing speeds up with effort. Keep bounded phases even on
        // long takes and stagger motion between characters.
        breathing += dt * (0.205 + 0.085*phase + 0.24*effort)
        sway += dt * (0.113 + 0.045*phase)
        breathing -= floorf(breathing)
        sway -= floorf(sway)
        let breath = sin(2 * Float.pi * breathing)
        let shift = sin(2 * Float.pi * sway)
        let lift = (0.86 + 0.14*shift) * breath
        let pupilTarget = resting + 0.1*startle
        pupil += (pupilTarget-pupil) * min(1,dt*4)
        // Interpolate vergence in reciprocal distance to bound near changes.
        let diopters = 1/focus + (1/focusMetres - 1/focus) * min(1,dt*12)
        focus = min(100,max(0.24,1/diopters))

        blinkAge = min(60,blinkAge+dt)
        blinkDelay = max(-1,blinkDelay-dt)
        if blinks == .responsive && blinkAge > 0.55 &&
            (startled || (pausing && blinkAge > 1.2) || (changed && blinkAge > 1.7)
             || (blinkDelay <= 0 && (!speaking || blinkDelay < -0.6))) {
            blinkAge = 0
            blinkDelay = 2.1 + 2.5 * variation() - rain*0.55
        }
        let blink = ease(blinkAge/0.066) * (1-ease((blinkAge-0.113)/0.124))
        let closure = max(blink, authored.blink)

        // Small saccades are anchored to the current target. Brief
        // aversion only follows sustained fixation, never a new stimulus.
        dartDelay -= dt
        if changed || closure > 0.9 {
            offset = .zero
            dartDelay = 0.18
        } else if dartDelay <= 0 {
            offset = SIMD2(variation()-0.5,variation()-0.5) * SIMD2(0.026,0.017)
            dartDelay = 0.24 + 0.47*variation()
        }
        let period = 2.8 + 1.6*phase
        if fixation >= period { fixation -= period }
        let elapsed = fixation
        let glance = target == nil || attention?.reduced == true ? 0 : ease((elapsed-1.56)/0.10)*(1-ease((elapsed-1.81)/0.17))
        let away = SIMD2<Float>(phase < 0.5 ? -0.093 : 0.093,-0.07) * glance
        let range = SIMD2<Float>(0.44,0.30)
        var aim = authored.gaze * (attention == nil ? range : SIMD2<Float>(0.16,0.22))
        aim += (attention?.eyes ?? .zero) + offset + away
        let eyeline = look(toward: simd_clamp(aim,-range,range))

        let smile = authored.smile
        let jaw = speaking ? authored.jaw : 0
        let round = speaking ? authored.round : 0
        let micro = sin(2 * Float.pi * (sway+breathing))
        let fallbackSeal: Float = speaking ? 1-ease(jaw/0.085) : 0
        let sample = FacialPerformance.Sample(gaze: simd_clamp(eyeline/range,-.one,.one),
            blink: closure, smile: smile, brow: min(1,max(-1,authored.brow + 0.29*startle + 0.024*micro)),
            jaw: jaw, round: round, blend: speaking ? authored.blend?.resolvingPressure(fallbackSeal) : nil)
        let squint = min(1,0.13*illumination*illumination + 0.37*rain + 0.08*effort)
        let side = (phase-0.5)*0.53 + 0.12*micro
        let tongue = min(1, jaw * (1.15 - 0.66*round))
        let seal = sample.lips?.press ?? fallbackSeal
        guard let face = PortraitExpression(sample: sample, focusMetres: focus,
            pupil: pupil, asymmetry: side, squint: squint, tongue: tongue, lipPress: seal)
        else { return nil }
        // The attention driver filters live responses. Limit discontinuities
        // when a track disappears, is replaced or resumes after an absence.
        head = follow(head, target: attention?.head, speed: 3.8, release: 0.16)
        torso = follow(torso, target: attention?.torso, speed: 1.2, release: 0.32)
        return Frame(expression: face, head: head, torso: torso,
                     breath: lift, weightShift: shift)
    }

    private mutating func look(toward target: SIMD2<Float>) -> SIMD2<Float> {
        // At 24, 30, 60 and 120 Hz the command moves on the same 120 Hz
        // grid. Other supported rates need at most five substeps per tick.
        let count = eyeResponse == nil ? 1 : (120 + rate - 1) / rate
        let seconds = dt / Float(count)
        for _ in 0..<count {
            let delta = target - gaze
            let speed: Float = 7.1
            gaze += delta * min(1, speed * seconds / max(0.00001, simd_length(delta)))
            // The target is within the angular limits and the response starts
            // at rest. It follows the bounded command, never a raw target jump.
            eyeResponse?.advance(toward: SIMD3(gaze, 0), angularFrequency: 120, seconds: seconds)
        }
        guard let filtered = eyeResponse?.value else { return gaze }
        return SIMD2(filtered.x, filtered.y)
    }

    private func follow(_ current: SIMD2<Float>, target: SIMD2<Float>?,
                        speed: Float, release: Float) -> SIMD2<Float> {
        let delta = (target ?? .zero) - current
        let gain = target == nil ? 1 - expf(-dt / release) : 1
        return current + delta * min(gain, speed * dt / max(0.00001, simd_length(delta)))
    }

    private func ease(_ t: Float) -> Float {
        let x = min(1,max(0,t))
        return x*x*(3-2*x)
    }

    /// Per-actor animation variation. No dependence on wall time or draw count.
    private mutating func variation() -> Float {
        sequence = sequence &* 6364136223846793005 &+ 1442695040888963407
        return Float(sequence >> 40) / 16_777_216
    }
}
