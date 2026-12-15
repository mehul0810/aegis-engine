import AegisCore
import AegisMetal
import AegisPhysics
import AVFoundation
import CryptoKit
import Foundation
import Metal

/// The fixture owns its tide datum, reed response and procedural rain.
private struct RoomWeatherSample: Equatable {
    let wind: SIMD3<Float>
    let impulse: SIMD3<Float>
    let waterHeight: Double
    let gain, sunlight: Float

    init(_ state: EnvironmentState) throws {
        guard let height = state.tideOffsetMeters(amplitude: 0.3),
              let aero = VehicleAerodynamics(dragArea: 1, downforceArea: 0.5, airDensity: 2)
        else { throw RenderError.resources }
        wind = SIMD3(Float(state.weather.windXCentimetersPerSecond), 0,
                     Float(state.weather.windZCentimetersPerSecond)) / 100
        guard let drag = aero.impulse(velocity: [10,0,0], wind: wind, up: [0,1,0], seconds: 0.01)
        else { throw RenderError.resources }
        impulse = drag
        waterHeight = 0.32 + height
        sunlight = 2 * state.daylightFraction
        gain = Float(state.weather.rainPermille) / 1000
    }

    /// A tenth-second excerpt, rendered without a microphone or speaker.
    func rainRMS() throws -> Double {
        let count = 4800
        guard let format = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 1),
              let input = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4800),
              let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4800),
              let samples = input.floatChannelData?[0] else { throw RenderError.resources }
        input.frameLength = 4800
        var seed: UInt32 = 739
        var filtered: Float = 0
        for i in 0..<count {
            seed = seed &* 1664525 &+ 1013904223
            let noise = Float(seed >> 8) / 8388608 - 1
            filtered += (noise - filtered) * 0.18
            samples[i] = gain * (noise - filtered) * 0.12
        }
        let engine = AVAudioEngine()
        let node = AVAudioPlayerNode()
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: format)
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 4800)
        node.scheduleBuffer(input)
        try engine.start()
        defer { node.stop(); engine.stop() }
        node.play()
        guard try engine.renderOffline(4800, to: output) == .success, output.frameLength == 4800,
              let pcm = output.floatChannelData?[0] else { throw RenderError.badCommand("Rain mix") }
        var power = 0.0
        for i in 0..<count { power += Double(pcm[i]) * Double(pcm[i]) }
        return sqrt(power / Double(count))
    }
}

extension RoomRoute {
    func weatherReplay(room: SceneMesh) async throws {
        let saved = host.renderer
        defer { host.renderer = saved }
        let limit = 16 << 20
        guard host.targets.width == 640, host.targets.height == 360,
              let dry = EnvironmentWeather(windXCentimetersPerSecond: 0, windZCentimetersPerSecond: 0,
                                           rainPermille: 0, wetnessPermille: 0),
              let rain = EnvironmentWeather(windXCentimetersPerSecond: 600, windZCentimetersPerSecond: 0,
                                            rainPermille: 1000, wetnessPermille: 1000),
              let clock = EnvironmentTransition(startMillisecondOfDay: 32400000, durationMilliseconds: 10800000,
                                                from: dry, to: rain),
              let clear = SceneAtmosphereProfile.Endpoint(dayHazeColor: [0.65,0.8,1], nightHazeColor: .zero, extinctionPerMeter: 0),
              let fog = SceneAtmosphereProfile.Endpoint(dayHazeColor: [0.45,0.52,0.61], nightHazeColor: .zero, extinctionPerMeter: 0.21),
              let budget = SceneSnapshotRendererBudget(maximumMeshes: 3, maximumInstances: 3, maximumResourceBytes: limit),
              let sceneBudget = SceneRenderSnapshotBudget(maximumViews: 1, maximumInstances: 3, maximumLogicalBytes: 8192),
              let waterID = SceneRenderIdentifier(rawValue: 701), let reedID = SceneRenderIdentifier(rawValue: 702)
        else { throw RenderError.resources }
        let profile = SceneAtmosphereProfile(clear: clear, storm: fog)
        func quad(_ points: [SIMD3<Float>], normal: SIMD3<Float>, color: SIMD3<Float>) throws -> SceneMesh {
            guard let material = SceneMesh.MetallicRoughness(metallic: 0, roughness: 0.35),
                  let mesh = SceneMesh(vertices: points.map { .init(position: $0, normal: normal) },
                    indices: [0,1,2,0,2,3], linearColor: color, metallicRoughness: material)
            else { throw RenderError.resources }
            return mesh
        }
        let water = try quad([[-2,0,0],[-2,0,1],[2,0,1],[2,0,0]], normal: [0,1,0], color: [0.04,0.25,0.36])
        let reed = try quad([[-0.04,0,0],[0.04,0,0],[0.01,1,0],[-0.01,1,0]], normal: [0,0,1], color: [0.25,0.5,0.07])
        host.renderer = try SceneSnapshotRenderer(device: saved.device, color: .bgra8Unorm_srgb,
            meshes: [.init(identifier: Self.meshID, mesh: room), .init(identifier: waterID, mesh: water),
                     .init(identifier: reedID, mesh: reed)], budget: budget, sharedBudget: host.assets.ledger)
        var hashes = Set<String>()
        var lastRMS = -1.0
        for (index, ms) in [0,5400000,10800000].enumerated() {
            let state = clock.sample(elapsedMilliseconds: UInt64(ms))
            let signal = try RoomWeatherSample(state)
            let rms = try signal.rainRMS()
            guard state.tideOffsetMeters(amplitude: .nan) == nil,
                  signal == (try RoomWeatherSample(clock.sample(elapsedMilliseconds: UInt64(ms)))),
                  abs(signal.impulse.x - [-1,-0.49,-0.16][index]) < 0.00001,
                  abs(signal.waterHeight - [0.32,0.17,0.02][index]) < 1e-8,
                  signal.sunlight == [1,1.5,2][index], rms > lastRMS, rms < 0.13,
                  index != 0 || rms == 0, abs(try signal.rainRMS() - rms) < 1e-6,
                  let air = profile.sample(state: state, outdoorExposure: 1, daylight: state.daylightFraction)
            else { throw RenderError.badCommand("Weather clock or sound") }
            lastRMS = rms
            func snapshot(light: Float, height: Double, wind: Float) throws -> RenderSceneSnapshot {
                let base = try scene(intensity: light)
                func place(_ id: SceneRenderIdentifier, _ offset: SIMD3<Double>, angle: Float = 0) throws -> SceneRenderInstance {
                    guard let position = Self.base.offset(by: offset),
                          let orientation = SceneRenderOrientation(xyzw: [0,0,sin(angle/2),cos(angle/2)]),
                          let pose = SceneRenderPose(position: position, orientation: orientation)
                    else { throw RenderError.resources }
                    return .init(identifier: id, entityIdentifier: id, meshIdentifier: id, previousPose: pose, currentPose: pose)
                }
                let extras = try [place(waterID, [0,height,3.3]), place(reedID, [-1.2,0,4.4], angle: -0.08 * wind)]
                guard let result = RenderSceneSnapshot(frameIdentifier: UInt64(index+1), interpolationAlpha: 1,
                    views: base.views, instances: base.instances + extras, budget: sceneBudget, localLights: nil,
                    atmospheres: [SnapshotLabScene.viewID: air]) else { throw RenderError.resources }
                return result
            }
            let view = try snapshot(light: signal.sunlight, height: signal.waterHeight, wind: signal.wind.x)
            let pixels = try await draw(view)
            let hash = SHA256.hash(data: pixels).map { String(format: "%02x", $0) }.joined()
            guard hashes.insert(hash).inserted, try await draw(view) == pixels else { throw RenderError.badCommand("Weather replay") }
            if index == 2 {
                for control in try [snapshot(light: 1, height: signal.waterHeight, wind: 6),
                                    snapshot(light: 2, height: 0.32, wind: 6),
                                    snapshot(light: 2, height: signal.waterHeight, wind: 0)] {
                    guard try await draw(control) != pixels else { throw RenderError.badCommand("Weather control invisible") }
                }
            }
            var elapsed = [Double]()
            for frame in 0..<35 {
                let start = DispatchTime.now().uptimeNanoseconds
                _ = try await draw(view)
                if frame >= 5 { elapsed.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6) }
            }
            let p95 = elapsed.sorted()[28]
            guard p95 < 33.34 else { throw RenderError.badCommand("Weather readback budget") }
            print("Room weather \(index) rms=\(rms) drag=\(signal.impulse.x) tideHeight=\(signal.waterHeight) p95MS=\(p95) bytes=\(host.renderer.logicalResourceByteCount) sha256=\(hash)")
            if ProcessInfo.processInfo.environment["AEGIS_CAPTURE_WEATHER"] == "1" {
                print("roomBGRA=\(pixels.base64EncodedString())")
            }
        }
    }
}
