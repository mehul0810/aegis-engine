import AegisCore
import AegisMetal
import AegisPlatform
import simd

/// Fixed, original lighting setups. Both native presentation and offscreen
/// replay consume the same diffuse probe, local light and exposure.
struct RigLighting {
    enum Setup: String { case overcast, interior, rain }
    let setup: Setup
    let probe: StreetDiffuseEnvironmentProbe
    let key: ScenePointLight
    let exposure: ToneMapPass.Exposure
    let wetness: Float
    let ambientLevel: Float

    init(_ setup: Setup, humanLight: Bool = false) throws {
        self.setup = setup
        typealias V = SIMD3<Float>
        let sky, floor, color: V
        let stops, intensity: Float
        switch setup {
        case .overcast:
            sky = [0.75,0.87,1.0]
            floor = [0.22,0.24,0.26]
            color = [0.84,0.93,1]
            stops = 0
            intensity = 4
            wetness = 0
        case .interior:
            sky = [0.62,0.44,0.32]
            floor = [0.25,0.18,0.13]
            color = [1,0.69,0.47]
            stops = -0.25
            intensity = 7
            wetness = 0
        case .rain:
            sky = [0.16,0.28,0.67]
            floor = [0.093,0.15,0.39]
            color = [0.26,0.65,1]
            stops = -1.25
            intensity = 8
            let (_, state) = try RouteWeather.stormSample(tick: 31)
            wetness = Float(state.weather.wetnessPermille)/1000
        }
        // A fixed adaptation level in the authored sky, before exposure.
        ambientLevel = simd_dot(sky, V(0.2126,0.7152,0.0722))
        var texels = [V]()
        for row in 0..<8 {
            let weight = 0.5 + 0.5 * cos((Float(row)+0.5)*Float.pi/8)
            let ambient = floor + (sky-floor)*weight
            for column in 0..<16 {
                var radiance = ambient
                if humanLight && setup == .rain {
                    // A broad warm shopfront on the +Z side and its dimmer
                    // return off wet paving. This is fixed in the world.
                    let longitude = 2*Float.pi*(Float(column)+0.5)/16 - Float.pi
                    let elevation = 2*weight-1
                    let front = max(0, sin(longitude-0.35))
                    let window = exp(-pow((elevation-0.16)/0.47,2))
                    let paving = exp(-pow((elevation+0.61)/0.30,2))
                    let fill = front*front*(window + 0.36*paving)
                    radiance += V(0.98,0.77,0.55)*fill
                }
                texels.append(radiance)
            }
        }
        guard let probe = StreetDiffuseEnvironmentProbe(width: 16, height: 8, linearRGB: texels),
              let key = ScenePointLight(position: [1.45,2.25,2.68], linearColor: color, range: 7,
                                        intensity: intensity, region: Bounds([-8,-8],[8,8])),
              let exposure = ToneMapPass.Exposure(stops: stops) else { throw RenderError.resources }
        self.probe = probe
        self.key = key
        self.exposure = exposure
    }
}
