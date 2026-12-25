import AegisCore
import simd

/// Diagnostic controls driven by the same physics and weather tick as traffic.
struct ConnectedHuman {
    static let build = HumanContactResponse.Build(hip: [0,0.9,0], knee: [0,0.45,0],
        ankle: .zero, shoulder: [0,1.45,0], wrist: [0.65,1.45,0])!
    static let fingers: [Float] = (0..<5).compactMap { digit in
        HumanContactResponse.curl(lengths: [0.04 + Float(digit)*0.001, 0.031],
                                  center: [0.036,0.06], radius: 0.014, maximumAngle: 1.45)
    }
    static let expression = FacialPerformance(expressions: [
        .init(tick: 0), .init(tick: 90, gaze: [0.5,0.1], blink: 0, smile: 0.4),
        .init(tick: 94, blink: 1), .init(tick: 99), .init(tick: 180)
    ], visemes: [.init(tick: 0), .init(tick: 80, articulation: .openVowel), .init(tick: 120)], maximumKeys: 8)!

    private var hair = PinnedSurfaceGuide(length: 0.2, maximumDeflection: 0.08, angularFrequency: 16)!
    private var coat = PinnedSurfaceGuide(length: 0.5, maximumDeflection: 0.16, angularFrequency: 9)!
    private var surface = SurfaceStep(seed: 17)
    private var strideDistance: Float = 0
    private var previous: SIMD3<Float>?
    private var lastVelocity: Float = 0
    private var lastSeen: UInt64?
    private(set) var contacts = 0
    private(set) var wetMarks = 0
    private(set) var remembered = 0
    private(set) var corrections = 0
    private(set) var holds = 0
    private(set) var historyUses = 0
    private(set) var energy: Double = 0

    mutating func advance(id: Int, tick: UInt64, point: SIMD2<Double>, delta: SIMD2<Double>,
                          grounded: Bool, weather: WeatherConsequenceState, seesCompanion: Bool) throws {
        let dt: Float = 1 / 60
        let speed = Float(simd_length(delta)) / dt
        strideDistance += speed * dt
        guard let pose = HumanContactResponse.solve(Self.build,
            hipToAnkle: 0.89 - 0.05 * abs(sin(strideDistance * 5)), lateralSpeed: (speed - lastVelocity) * 0.5,
            supportHalfWidth: 0.1, centerOffset: 0.01) else { throw PopulationCheck.Failure.navigation }
        if pose.correctStep { corrections += 1 }
        lastVelocity = speed
        let holding = speed < 0.05 && Self.build.reach > 0.55
        guard !holding || Self.fingers.count == 5 else { throw PopulationCheck.Failure.navigation }
        if holding { holds += 1 }
        let curl = holding ? Self.fingers[1] : 0
        guard let face = Self.expression.sample(at: Double((tick + UInt64(id)) % 180)) else {
            throw PopulationCheck.Failure.navigation
        }
        let exposed = point.x < 7.2
        let wind = exposed ? weather.windSpeedMPS : 0
        let film = exposed ? weather.puddleWetness : 0
        let roughness = 0.5 - 0.22 * film + 0.08 * pose.wrinkle
        let tearHighlight = (1 - face.blink) * (1 - roughness)
        guard hair.advance(lateral: wind * 0.01, outward: speed * 0.02, seconds: dt),
              coat.advance(lateral: wind * 0.02, outward: speed * 0.04, seconds: dt),
              surface.advance(seconds: dt) else { throw PopulationCheck.Failure.navigation }

        if seesCompanion { lastSeen = tick }
        if !seesCompanion, let lastSeen, tick - lastSeen <= 30 { remembered += 1 }
        if grounded && strideDistance >= 0.58 {
            strideDistance -= 0.58
            guard let cue = surface.contact(id: tick, grounded: true,
                at: SIMD2(Float(point.x), Float(point.y)), heading: delta.x < 0 ? -1.57 : 1.57,
                material: exposed ? .stone : .timber, wetness: film, force: min(1, max(0.2,speed/2)),
                footwear: .hard, action: .walk),
                  let spatial = cue.spatial(height: 0, listener: [5,1.6,6], listenerRight: [1,0,0])
            else { throw PopulationCheck.Failure.traffic }
            contacts += 1
            if surface.trail.marks.last?.contactID == tick { wetMarks += 1 }
            energy += Double(spatial.gain.x + spatial.gain.y)
        }
        let vertex = SIMD3(Float(point.x), 1 + pose.radialScale * 0.05 + face.jaw * 0.02,
                           Float(point.y) + curl * 0.02) + hair.offset + coat.offset
        if let previous, tick != 361 {
            let motion = vertex - previous
            guard simd_length(motion) < 0.25 else { throw PopulationCheck.Failure.traffic }
            energy += Double(simd_length(motion))
            historyUses += 1
        }
        previous = vertex
        energy += Double(roughness + tearHighlight + face.gaze.x + pose.wrinkle)
    }
}
