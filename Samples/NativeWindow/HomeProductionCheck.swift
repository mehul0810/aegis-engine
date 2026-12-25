import AegisCore
import AegisMetal
import AegisPlatform
import Foundation
import Metal
import simd

extension HomeScene {
    /// Windowless AA production verification, visual capture, ablation checks,
    /// audio event validation, and M1 Max GPU benchmark for Courtyard House V2.
    func verifyProductionV2(uhd: Bool = false, mfx: Bool = false) async throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw HomeCheckError.failed("Metal device unavailable")
        }

        // 1. Validate Courtyard House audio & weather coupling along key gameplay actions.
        let audio = HomeAudio()
        audio.reset(walk: walk)
        try walk.update([.focus(true)], time: 0)
        var t = 0.0
        func stepKey(_ key: UInt16, _ frames: Int = 1) throws {
            try walk.update([.key(key, down: true)], time: t)
            for _ in 0..<frames {
                t += 1.0 / 60.0
                try walk.update([], time: t)
                let pos = walk.state.player + SIMD3(0, 1.59, 0)
                let weather = walk.state.weather == 1
                    ? WeatherConsequenceState(rainIntensity: 0.95, fogDensity: 0.35, windSpeedMPS: 8, puddleWetness: 0.8)!
                    : WeatherConsequenceState.clear
                audio.update(walk: walk, cameraPos: pos, cameraForward: SIMD3(0, 0, -1),
                             weather: weather, elapsedSeconds: t)
            }
            try walk.update([.key(key, down: false)], time: t)
        }
        try stepKey(13, 195) // walk to patio door
        try stepKey(14)      // open patio door
        try stepKey(13, 64)  // step onto deck
        try stepKey(2, 34)   // approach partner
        try stepKey(14)      // greet partner
        try stepKey(0, 34)   // step toward pool
        try stepKey(13, 94)  // enter pool
        guard audio.footstepCount >= 5, audio.doorCount >= 1, audio.greetingCount >= 1, audio.splashCount >= 1 else {
            throw HomeCheckError.failed("Audio triggers incomplete: steps=\(audio.footstepCount) doors=\(audio.doorCount) greet=\(audio.greetingCount) splash=\(audio.splashCount)")
        }
        walk.state = HomeState()
        audio.reset(walk: walk)
        print("Courtyard V2 audio & gameplay triggers verified: steps=\(audio.footstepCount) doors=\(audio.doorCount) greet=\(audio.greetingCount) splash=\(audio.splashCount)")

        // 2. Build Production Forward+ V2 renderer.
        let settings: HomeProductionRenderer.Settings
        if mfx {
            settings = .mfx4K
        } else if uhd {
            settings = .native4K
        } else {
            settings = .interactive1080p
        }
        let renderer = try HomeProductionRenderer(device: device, home: self, settings: settings)
        let outW = settings.outputWidth, outH = settings.outputHeight
        let texDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm_srgb, width: outW, height: outH, mipmapped: false)
        texDesc.usage = [.renderTarget, .shaderRead]
        texDesc.storageMode = .shared
        guard let outputTex = device.makeTexture(descriptor: texDesc) else {
            throw HomeCheckError.failed("Output texture allocation failed")
        }

        var nextFrame: UInt64 = 1
        func capture(enableCSM: Bool = true, enableGI: Bool = true, enableSS: Bool = true) throws -> (Data, HomeProductionRenderer.FrameTelemetry) {
            renderer.resetHistory()
            let tel = try renderer.renderFrame(
                home: self, output: outputTex, aspect: Float(outW) / Float(outH),
                frameID: nextFrame, snapWeatherToMode: true,
                enableCSMOverride: enableCSM, enableProbeGIOverride: enableGI, enableSSOverride: enableSS)
            nextFrame &+= 1
            var pixels = [UInt8](repeating: 0, count: outW * outH * 4)
            pixels.withUnsafeMutableBytes {
                outputTex.getBytes($0.baseAddress!, bytesPerRow: outW * 4,
                                   from: MTLRegionMake2D(0, 0, outW, outH), mipmapLevel: 0)
            }
            return (Data(pixels), tel)
        }

        var captures: [(String, Data)] = []

        // 3. Key cinematic + gameplay verification views.
        walk.state = HomeState()
        let (living, telLiving) = try capture()
        captures.append(("v2-living", living))

        // Ablation checks on living room + garden views.
        walk.state = HomeState()
        walk.state.player = [0, 0, 13.8]
        walk.state.pitch = 0.23
        let (garden, _) = try capture()
        let (repeatGarden, _) = try capture()
        guard garden == repeatGarden else {
            try writeWeatherCaptures([("garden-first", garden), ("garden-repeat", repeatGarden)],
                                     width: outW, height: outH)
            throw HomeCheckError.failed("Garden baseline changed after reset")
        }
        let (gardenNoCSM, _) = try capture(enableCSM: false)
        let (gardenNoGI, _) = try capture(enableGI: false)
        let (gardenNoSS, _) = try capture(enableSS: false)
        guard gardenNoCSM != garden else { throw HomeCheckError.failed("CSM ablation produced no change") }
        guard gardenNoGI != garden else { throw HomeCheckError.failed("Probe GI ablation produced no change") }
        guard gardenNoSS != garden else { throw HomeCheckError.failed("GTAO/SSR/Fog ablation produced no change") }
        captures.append(("v2-garden", garden))

        walk.state = HomeState()
        walk.state.player = [-1.03, 0, 0.24]
        walk.state.yaw = -0.94
        walk.state.pitch = -0.21
        let (kitchen, _) = try capture()
        captures.append(("v2-kitchen", kitchen))

        walk.state = HomeState()
        walk.state.player = [0, 0, -6.4]
        walk.state.pitch = -0.36
        walk.state.rear = true
        let (deck, _) = try capture()
        captures.append(("v2-deck", deck))

        walk.state.weather = 1
        let (rain, _) = try capture()
        guard rain != deck else { throw HomeCheckError.failed("Rain weather produced no change") }
        captures.append(("v2-rain", rain))

        walk.state.weather = 2
        let (night, _) = try capture()
        guard night != deck else { throw HomeCheckError.failed("Night weather produced no change") }
        captures.append(("v2-night", night))

        walk.state = HomeState()
        walk.state.player = [1.32, 0, 14.44]
        walk.state.yaw = atan2(Float(2.78), 3.84)
        walk.state.pitch = -0.17
        let (parking, _) = try capture()
        captures.append(("v2-parking", parking))

        try walk.update([.key(15, down: true), .key(15, down: false)], time: 0)
        walk.state = HomeState()
        walk.state.player = [2.2, 0, -7.3]
        walk.state.yaw = .pi
        walk.state.pitch = 0.065
        walk.state.female = true
        let (portraitM, _) = try capture()
        captures.append(("v2-portraitM", portraitM))

        walk.state.female = false
        walk.state.yaw = .pi
        walk.state.pitch = -0.13
        let (portraitF, _) = try capture()
        captures.append(("v2-portraitF", portraitF))

        // Add night garden shot so we inspect warm glowing sconces, interior spill, and bollards.
        walk.state = HomeState()
        walk.state.player = [0, 0, 13.8]
        walk.state.pitch = 0.23
        walk.state.weather = 2
        let (evening, _) = try capture()
        captures.append(("v2-evening", evening))

        if !uhd && !mfx {
            try writeWeatherCaptures(captures, width: outW, height: outH)
        } else if ProcessInfo.processInfo.environment["AEGIS_WEATHER_EVIDENCE_DIR"] != nil {
            try writeWeatherCaptures(captures, width: outW, height: outH)
        }

        // 4. Deterministic benchmark on a busy camera pan across the front garden/house.
        walk.state = HomeState()
        walk.state.player = [0, 0, 13.8]
        walk.state.pitch = 0.21
        renderer.resetHistory()
        for i in 0..<4 {
            walk.state.yaw = Float(i) * 0.01
            _ = try renderer.renderFrame(home: self, output: outputTex,
                                         aspect: Float(outW) / Float(outH), frameID: nextFrame,
                                         snapWeatherToMode: true)
            nextFrame &+= 1
        }
        var gpuTimes: [Double] = []
        var cpuTimes: [Double] = []
        for i in 0..<24 {
            walk.state.yaw = Float(i) * 0.015 - 0.18
            let tel = try renderer.renderFrame(home: self, output: outputTex,
                                               aspect: Float(outW) / Float(outH), frameID: nextFrame,
                                               snapWeatherToMode: true)
            gpuTimes.append(tel.gpuMilliseconds)
            cpuTimes.append(tel.cpuEncodeMilliseconds)
            nextFrame &+= 1
        }
        gpuTimes.sort()
        cpuTimes.sort()
        func pct(_ vals: [Double], _ p: Double) -> Double {
            vals[min(vals.count - 1, max(0, Int((Double(vals.count - 1) * p).rounded())))]
        }

        print(String(format: """
            Courtyard House Forward+ V2 Check PASSED (%@)
              Output: %dx%d (render %dx%d, MetalFX2x=%@)
              Geometry: %d verts, %d tris, %d batches, %d active inst, %d materials
              Texture Arrays: %d albedo, %d normal, %d ORM slices (%.2f MiB mipmapped)
              Lighting: %d clustered lights, 4-cascade %dpx CSM, 12x4x14 L2 SH probe GI
              CPU encode p50/p95 ms: %.3f / %.3f
              GPU frame  p50/p95/max ms: %.3f / %.3f / %.3f (%.1f FPS p50)
              Ablations: CSM=changed, ProbeGI=changed, GTAO/SSR/Fog=changed, Rain=changed, Night=changed
            """,
            device.name,
            outW, outH, settings.renderWidth, settings.renderHeight, renderer.mfxPass != nil ? "on" : "off",
            renderer.vertexCount, renderer.triangleCount, renderer.batchCount, telLiving.instanceCount, renderer.materialCount,
            renderer.albedoSliceCount, renderer.normalSliceCount, renderer.ormSliceCount,
            Double(renderer.logicalTextureBytes) / 1_048_576.0,
            telLiving.localLightCount, settings.shadowResolution,
            pct(cpuTimes, 0.5), pct(cpuTimes, 0.95),
            pct(gpuTimes, 0.5), pct(gpuTimes, 0.95), gpuTimes.last ?? 0,
            1000.0 / max(pct(gpuTimes, 0.5), 0.001)
        ))
    }
}
