import AegisCore
import AegisPhysics
import Darwin

private enum AudioFault: Error { case support, cue, voices, obstruction, mix, budget }

/// Engine-authored client. Make four successive support contacts, then
/// replay the same strikes from three listener positions offline.
private struct Strike {
    let cue: SurfaceStep.Cue
    let barrierDistance: Float

    static func route() throws -> [Strike] {
        let world = try PhysicsWorld(maxBodies: 6)
        try world.enableContactEvents()
        let wall = try world.createBox(position: [6, 1, -1], halfExtent: [8, 1, 0.1], motion: .stationary)
        let surfaces: [SurfaceStep.Material?] = [nil, .timber, .shallowWater, .stone]
        let actions: [SurfaceStep.Action] = [.walk, .run, .slide, .land]
        var floors = [PhysicsBody]()
        var mapping = [PhysicsBody: SurfaceStep.Material]()
        for (index, material) in surfaces.enumerated() {
            let floor = try world.createBox(position: [Float(index * 4), -0.5, 0],
                                            halfExtent: [1.5, 0.5, 0.75], motion: .stationary)
            floors.append(floor)
            mapping[floor] = material
        }
        var steps = SurfaceStep(seed: 19)
        var strikes = [Strike]()
        for (index, floor) in floors.enumerated() {
            let foot = try world.createSphere(position: [Float(index * 4), 0.49, 0],
                                              radius: 0.5, motion: .dynamic)
            try world.step(seconds: 1 / 60)
            let batch = try world.drainContactEvents()
            let began = batch.events.filter { $0.phase == .began }
            guard batch.discardedCount == 0, began.count == 1, let hit = began.first,
                  !hit.isSensor, hit.penetration >= 0,
                  (hit.first == floor && hit.second == foot && hit.normal.y > 0.99) ||
                  (hit.second == floor && hit.first == foot && hit.normal.y < -0.99)
            else { throw AudioFault.support }
            func contact(grounded: Bool) -> SurfaceStep.Cue? {
                steps.contact(id: hit.step, grounded: grounded, at: [hit.point.x, hit.point.z],
                              heading: 0, material: mapping[floor], wetness: 0, force: 0.8,
                              footwear: index == 0 ? .soft : .hard, action: actions[index])
            }
            guard contact(grounded: false) == nil, let cue = contact(grounded: true),
                  contact(grounded: true) == nil, cue.material == (surfaces[index] ?? .stone)
            else { throw AudioFault.cue }

            let origin = hit.point + SIMD3<Float>(0, 0.1, 0)
            guard let barrier = try world.raycast(from: origin, displacement: [0, 0, -2], filter: .stationary),
                  barrier.body == wall,
                  try world.raycast(from: origin, displacement: [0, 0, 8], filter: .stationary) == nil
            else { throw AudioFault.obstruction }
            strikes.append(Strike(cue: cue, barrierDistance: barrier.distance))
            try world.remove(foot)
        }
        guard Set(strikes.map { $0.cue.variant }).count == 4, strikes[0].cue.wetness == 0,
              strikes[2].cue.wetness == 1, strikes[3].cue.wetness > 0 else { throw AudioFault.cue }
        return strikes
    }

    /// Short, deterministic synthetic sounds. The game chooses the material
    /// timbre, attack, rustle and priority. No external recordings are needed.
    private func synthesize(rustle: Bool) throws -> AudioCueMixer.Clip {
        let base: Int = switch cue.material { case .stone: 48; case .timber: 72; case .shallowWater: 26 }
        let period = rustle ? 11 : base + 2 * cue.variant
        let count = rustle ? 200 : 400
        let samples = (0..<count).map { i -> Float in
            let phase = Float(i % period) / Float(period)
            let wave = abs(phase - 0.5) * 4 - 1
            let decay = 1 - Float(i) / Float(count)
            let envelope = cue.action == .slide ? decay : decay * decay
            let splash = Float(i * 13 % 19 - 9) / 9
            return envelope * (wave * 0.6 + splash * cue.wetness * 0.25)
        }
        return try AudioCueMixer.Clip(monoSamples: samples, sampleRate: 48_000)
    }

    func mix(listenerZ: Float, spare: Bool = false) throws -> [SIMD2<Float>] {
        var mixer = try AudioCueMixer(maximumVoices: spare ? 2 : 1)
        if spare {
            // A missing or malformed source must leave this tick silent.
            do {
                _ = try AudioCueMixer.Clip(monoSamples: [.nan], sampleRate: 48_000)
                throw AudioFault.cue
            } catch AudioCueMixer.Failure.invalidSample {}
            guard try mixer.render(frames: 1) == [.zero] else { throw AudioFault.mix }
        }
        let impact = try synthesize(rustle: false)
        let fabric = try synthesize(rustle: true)
        let blocked = listenerZ < 0 && barrierDistance < abs(listenerZ)
        func position(level: Float, pitch: Float) throws -> SpatialAudioCue {
            guard let cue = SpatialAudioCue(offset: [0, 0, -listenerZ], listenerRight: [1, 0, 0],
                                            obstruction: blocked ? 1 : 0, level: level, pitch: pitch)
            else { throw AudioFault.cue }
            return cue
        }
        let body = try position(level: cue.gain, pitch: cue.pitch)
        let rustle = try position(level: cue.rustle, pitch: 1)
        guard mixer.play(fabric, spatial: rustle, priority: 1) == .started,
              mixer.play(impact, spatial: body, priority: 2) == (spare ? .started : .replaced),
              mixer.play(fabric, spatial: rustle, priority: 1) == .refused,
              mixer.logicalSampleBytes == (spare ? 2400 : 1600) else { throw AudioFault.voices }
        let samples = try mixer.render(frames: 800)
        guard samples.first != .zero, samples.allSatisfy({ abs($0.x) < 1 && abs($0.y) < 1 }),
              mixer.activeVoices == 0, mixer.logicalSampleBytes == 0 else { throw AudioFault.mix }
        return samples
    }
}

func checkSpatialContacts() throws {
    var previous = [[SIMD2<Float>]]()
    var peakCPU: Double = 0
    for pass in 0..<2 {
        let strikes = try Strike.route()
        var replay = [[SIMD2<Float>]]()
        let start = clock()
        for strike in strikes {
            let near = try strike.mix(listenerZ: 2)
            let far = try strike.mix(listenerZ: 8)
            let wall = try strike.mix(listenerZ: -2)
            let both = try strike.mix(listenerZ: 2, spare: true)
            guard near != both else { throw AudioFault.mix }
            for i in near.indices {
                for channel in 0..<2 {
                    guard abs(far[i][channel] - near[i][channel] / 4) < 0.00001,
                          abs(wall[i][channel] - near[i][channel] / 5) < 0.00001
                    else { throw AudioFault.mix }
                }
            }
            replay += [near, far, wall, both]
        }
        let end = clock()
        guard start >= 0, end >= start, replay.count == 16,
              pass == 0 || replay == previous else { throw AudioFault.mix }
        peakCPU = max(peakCPU, Double(end - start) * 1000 / Double(CLOCKS_PER_SEC))
        previous = replay
    }
    print("contact audio offline: 2 × 4 strikes, 0 variant repeats, onset frame 0, 2400 logical sample bytes, peak CPU ms per 16 mixes", peakCPU)
    guard peakCPU <= 10 else { throw AudioFault.budget }
}
