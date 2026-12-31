import AegisCore
import AegisMetal
import simd

/// Original, bounded variants of the same diagnostic head. The light
/// field is fixed for a take, so the iris can use the adapted aperture.
struct RigFace {
    enum Shape: String { case soft, angular }
    let shape: Shape
    let illumination: Float
    let pupilRadius: Float

    init(shape: Shape, illumination: Float) throws {
        guard let pupil = PortraitActing.restingPupil(illumination: illumination) else {
            throw RenderError.resources
        }
        self.shape = shape
        self.illumination = illumination
        pupilRadius = 0.23 + 0.39*pupil
    }

    // The fitted neck, pinnae and hands share one tissue material.
    // Guard rows separate the contact shadows at the portrait mip levels.
    static func neckV(_ v: Float) -> Float { 0.58 + 0.38*v }
    static func earV(_ v: Float) -> Float { 0.29 + 0.20*v }
    static func handV(_ v: Float) -> Float { 0.20*v }

    static func contact(u: Float, v: Float) -> Float {
        let angle = 2*Float.pi*u
        let throat = RigMotion.ease((v-neckV(0.28))/0.16)
        let front = RigMotion.ease((sin(angle)+0.65)/1.5)
        let jaw = throat * (0.23 + 0.24*front)
        let bowl = 1-RigMotion.ease((v-earV(0.1))/0.08)
        let ear = RigMotion.ease((v-handV(1))/0.08) * bowl
        return max(jaw,0.45*ear)
    }

    var diffusion: SIMD3<Double> {
        shape == .soft ? [0.0041,0.0019,0.0011] : [0.0032,0.00145,0.00085]
    }

    // Cache just the eased eyeline and the expressive brow. A half-speed
    // sample or scrub must never consume a second blink or advance the RNG.
    func cues(take: FacialPerformance, through end: Int) throws -> [SIMD3<Float>] {
        guard (0...576).contains(end),
              var actor = PortraitActing(actorID: shape == .soft ? 7 : 11, ticksPerSecond: 60,
                                         blinks: .authored, gazeResponse: .eased)
        else { throw RenderError.resources }
        return try (0...end).map { tick in
            guard let key = take.sample(at: Double(tick)),
                  let frame = actor.advance(tick: UInt64(tick), authored: key, focusMetres: 2,
                                            speaking: false, illumination: illumination)
            else { throw RenderError.resources }
            let sample = frame.expression.sample
            return SIMD3(sample.gaze, max(0,min(0.5,sample.brow)))
        }
    }

    // Keep the tooth margin on the head and the lip pigment on the
    // deforming lip patches. No new materials or additional draw ranges.
    func pigment(_ surface: RigStudy.Surface) throws -> SceneMesh.BaseColor {
        let width = surface == .mouth ? 32 : 64
        var pixels = [UInt8]()
        for j in 0..<16 {
            let v = (Float(j)+0.5)/16
            for i in 0..<width {
                let u = (Float(i)+0.5)/Float(width)
                let t = 2*u-1
                let rgb: SIMD3<Float>
                if surface == .enamel {
                    let x = abs(t)*1.95 + 0.03*t
                    let d = abs(x-x.rounded())
                    let split = exp(-d*d*112)
                    let margin = RigMotion.ease((v - 0.50 + 0.09*cos(2 * .pi*x))/0.14)
                    let tooth = SIMD3<Float>(249,246,236)*(1-0.53*split-0.17*t*t)
                    rgb = tooth + (SIMD3<Float>(190,103,106)-tooth)*margin
                } else if surface == .mouth {
                    // Shared recess map. Darken the ends and far wall
                    // of the oral cavity and the two nasal openings.
                    let falloff = exp(-1.8*t*t - 5*pow(v-0.24,2))
                    rgb = SIMD3<Float>(116,94,94) + SIMD3<Float>(114,123,120)*falloff
                } else {
                    let seam = pow(abs(2*v-1),3)
                    let line = sin(126*u + 0.65*sin(47*u+v*3) + t*v*2)
                    let value = 0.97 - 0.14*t*t - 0.09*seam - 0.10*pow(max(0,line),4)
                    rgb = SIMD3<Float>(255,226,224)*value
                }
                pixels += [UInt8(rgb.x), UInt8(rgb.y), UInt8(rgb.z), 255]
            }
        }
        guard let map = SceneMesh.BaseColor(width: width, height: 16, rgba: pixels)
        else { throw RenderError.resources }
        return map
    }
}
