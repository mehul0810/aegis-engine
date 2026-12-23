import AegisAssets
import AegisCore
import AegisMetal
import AegisPlatform
import Foundation
import Metal

enum HomeCheckError: Error {
    case failed(String)
}

extension HomeScene {
    private func exercise() async throws {
        var time = 0.0
        try walk.update([.focus(true)],time: time)
        func press(_ key: UInt16, _ frames: Int = 1) throws {
            try walk.update([.key(key,down:true)],time: time)
            for _ in 0..<frames {
                time += 1.0/60
                try walk.update([],time: time)
            }
            try walk.update([.key(key,down:false)],time: time)
        }
        func check(_ ok: Bool, _ label: String) throws {
            if !ok { throw HomeCheckError.failed("\(label) at \(walk.state.player), partner \(walk.partner)") }
        }
        try press(13,195)
        try check(walk.state.player.z > -5 && walk.interaction == "Open patio","closed patio")
        try press(14)
        try press(13,64)
        try press(2,34)
        try press(14)
        try check(walk.wave > 0 && walk.state.greeted,"greet")
        try press(0,34)
        try press(13,94)
        try check(walk.state.swimming && walk.state.swam,"swim")
        try press(1,241)
        try check(walk.state.returned,"return")
        let saved = walk.state, companion = walk.partner, tick = walk.ticks
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let data = try walk.payload()
        walk.enableRecording(directory)
        try walk.update([.key(35,down:true),.key(35,down:false)],time:time)
        await walk.pendingSave?.value
        try check(walk.saveMessage == "Saved","save key")
        defer { try? FileManager.default.removeItem(at: directory) }
        do {
            try HomeWalk.publish(data,in:directory)
            throw HomeCheckError.failed("overwrote checkpoint")
        } catch CheckpointStore.Failure.unavailable {}
        try press(15)
        try check(walk.state == HomeState(),"reset")
        let store = try CheckpointStore(directory: directory)
        try walk.restore(from: store)
        try check(walk.state == saved && walk.partner == companion && walk.ticks == tick,"restore")
        let fresh = try HomeScene().walk
        try fresh.restore(from: store)
        try check(fresh.state == saved && fresh.partner == companion,"fresh session")
        fresh.state.player = [4.1,0,10.6]
        do {
            _ = try fresh.payload()
            throw HomeCheckError.failed("saved inside vehicle")
        } catch CheckpointStore.Failure.invalid {}
        fresh.state.player = [2.5,0,10.6]
        guard var legacy = try JSONSerialization.jsonObject(with:fresh.payload()) as? [String:Any],
              var home = legacy["home"] as? [String:Any] else { throw HomeCheckError.failed("legacy record") }
        legacy.removeValue(forKey:"driveway")
        home["player"] = [4.1,0,10.6]
        legacy["home"] = home
        let prior = directory.appendingPathComponent("prior")
        try HomeWalk.publish(JSONSerialization.data(withJSONObject:legacy),in:prior)
        fresh.state = HomeState()
        try fresh.restore(from:CheckpointStore(directory:prior))
        try check(fresh.state.player == [2.5,0,10.6],"prior garden save")
        try press(15)
        try press(1,120)
        try press(14)
        try press(1,100)
        try check(walk.state.player.z > 6,"front garden")
        try press(15)
        try press(1,75)
        try press(0,86)
        try check(walk.state.player.x < -2.4,"guest room")
        try press(2,86)
        try press(13,27)
        try press(2,85)
        try check(walk.state.player.x > 2.4,"powder room")
        try press(15)
        try press(1,113)
        try press(2,227)
        try press(13,273)
        try check(walk.state.player.y == 3.4 && walk.state.player.z < -3.7,"first landing")
        try press(0,49)
        try press(1,273)
        try press(0,178)
        try press(13,201)
        for key: UInt16 in [0,2] {
            try press(key,86)
            try press(1,130)
            try check(abs(walk.state.player.x) > 2.4 && walk.state.player.z > 1.7,"bedroom en suite")
            try press(13,130)
            try press(key == 0 ? 2 : 0,86)
        }
        try press(13,133)
        try check(walk.state.player.z < -5.8,"balcony")
        try press(1,334)
        try press(2,178)
        try press(2,49)
        try press(13,273)
        try check(walk.state.player.y == 6.8,"terrace")
        try press(1,273)
        try press(0,49)
        try press(13,273)
        try press(2,49)
        try press(1,273)
        try check(walk.state.player.y == 0 && walk.state.player.z > 3,"descent")
        try press(15)
        walk.state.player = [2.5,0,9.2]
        try press(14)
        try check(walk.seatLook == nil,"entry outside door")
        walk.state.player = [2.5,0,10.6]
        let standing = walk.state
        try press(14)
        try check(walk.seatLook != nil,"driver door")
        let parkedSave = directory.appendingPathComponent("parked")
        try HomeWalk.publish(walk.payload(),in:parkedSave)
        let parkedStore = try CheckpointStore(directory:parkedSave)
        try walk.restore(from:parkedStore)
        try check(walk.seatLook == nil && walk.state == standing,"restore on foot")
        try press(14)
        try press(13,30)
        try press(123,60)
        try check(walk.state == standing && walk.seatLook?.x == -1.52,"seated controls")
        try press(14)
        try check(walk.seatLook == nil && walk.state == standing,"exit car")
        try press(14)
        try press(15)
        try check(walk.seatLook == nil && walk.state == HomeState(),"reset from car")
        try press(8); try press(5); try press(17); try press(37)
        try check(walk.state.thirdPerson && walk.state.female && walk.state.weather == 1 && !walk.state.lamps,"switches")
        let p = walk.state
        try walk.update([.key(13,down:true),.focus(false)],time: time)
        try walk.update([.focus(true)],time: time+10)
        try walk.update([],time: time+10.1)
        try check(walk.state == p,"focus")
        try walk.update([.key(15,down:true),.key(15,down:false)],time: time+10.2)
        print("Home route passed: doors, greeting, swim, return, checkpoint, garden, both flights up/down, controls, focus.")
    }

    func verify(uhd: Bool, frontMovie: Bool = false, measureLocalShadows: Bool = false) async throws {
        if !frontMovie {
            for surface in HomeSurface.allCases {
                var damaged = try surface.load()
                damaged[0] ^= 1
                guard !surface.accepts(damaged), !surface.accepts(damaged.dropLast()),
                      surface.accepts(try surface.load()) else { throw HomeCheckError.failed("surface recovery") }
            }
            try verifyFigures()
            try HomeScene().walk.verifyCompanion()
            try await exercise()
        }
        let width = uhd ? 3840 : 960, height = uhd ? 2160 : 540
        let limits = try Self.limits()
        let renderer = try SceneSnapshotRenderer(color: .bgra8Unorm_srgb, meshes: meshes,
            budget: limits.rendererBudget, sharedBudget: limits.sharedBudget)
        let targets = try SceneSnapshotRenderTargetSet(device: renderer.device, colorPixelFormat: .bgra8Unorm_srgb,
            width: width,height: height,allocationBudgetBytes: limits.maximumTargetAllocationBytes,
            residencyBudget: limits.targetBudget)
        let readback = try WeatherReadback(device: renderer.device,width: width,height: height)
        let id = SnapshotLabScene.viewID
        var timedGPU: [Double] = []
        var recordGPU = false
        func render(shadows: Bool = true, windows: Bool = true, skyLighting: Bool = true,
                    indirect: Bool = true, floorReturns: Bool = true, deckSky: Bool = true, plants: Bool = true, distantPalmsOnly: Bool = false,
                    grasses: Bool = true, reflectedSky: Bool = true, neighborhood: Bool = true, parked: Bool = true, succulents: Bool = true, vehicleGlass: Bool = true, cabin: Bool = true, expression: Bool = true) throws -> Data {
            guard let scene = snapshot(16/9,readback.nextFrameID(),shadows: shadows,windows: windows,skyLighting: skyLighting,
                                       indirect: indirect, floorReturns: floorReturns, deckSky: deckSky, plants: plants, distantPalmsOnly: distantPalmsOnly,
                                       grasses: grasses, reflectedSky: reflectedSky, neighborhood: neighborhood, parked: parked, succulents: succulents, vehicleGlass: vehicleGlass, cabin: cabin, expression: expression) else { throw HomeCheckError.failed("snapshot") }
            let frame = try renderer.beginFrame()
            defer { frame.abandon() }
            let pass = targets.makeRenderPassDescriptor(atmosphere: scene.atmospheres[id],
                                                        fallback: MTLClearColorMake(0,0,0,1))
            _ = try renderer.encode(snapshot: scene, viewIdentifier: id, renderTargets: targets,pass: pass,frame: frame)
            let pixels = try readback.finish(frame,texture: targets.colorTexture)
            if recordGPU {
                guard frame.gpuStartTime > 0, frame.gpuEndTime > frame.gpuStartTime else {
                    throw HomeCheckError.failed("local-shadow GPU timing")
                }
                timedGPU.append((frame.gpuEndTime - frame.gpuStartTime) * 1000)
            }
            return pixels
        }
        if frontMovie {
            // No desktop capture. Emit only game pixels, one bounded camera pass.
            var info = stat()
            guard fstat(STDOUT_FILENO,&info) == 0, info.st_mode & S_IFMT == S_IFIFO else {
                throw HomeCheckError.failed("pipe stdout to a raw BGRA video encoder")
            }
            for i in 0..<360 {
                let dusk = i >= 240
                walk.state.weather = dusk ? 2 : 0
                let t = dusk ? Float(i-240)/119 : Float(i)/239
                let u = t*t*(3-2*t)
                let x = dusk ? 2.65*(1-u) : -3.4+4.4*u
                let z = dusk ? 13.75+3.1*u : 17.9-3.75*u
                walk.state.player = [x,0.66*(1-u),z]
                walk.state.yaw = atan2(-x,z-5.4)
                walk.state.pitch = 0.113+0.044*sin(.pi*t)
                try FileHandle.standardOutput.write(contentsOf: render())
            }
            return
        }
        walk.state.thirdPerson = true
        walk.state.player = [-5,0,4]
        guard let camera = snapshot(16/9,1)?.views.first?.currentCameraPose, camera.position.meters.z < 5
        else { throw HomeCheckError.failed("camera crossed guest window") }
        walk.state = HomeState()
        walk.state.weather = 1
        guard let inside = snapshot(16/9,1), inside.rain == nil else { throw HomeCheckError.failed("rain over glass") }
        walk.state = HomeState()
        let initial = try render()
        var captures = [("living",initial)]
        walk.state.player = [-1.03,0,0.24]
        walk.state.yaw = -0.94
        walk.state.pitch = -0.21
        let kitchen = try render()
        captures.append(("kitchen",kitchen))
        walk.state.lamps = false
        guard try render() != kitchen else { throw HomeCheckError.failed("kitchen lights") }
        walk.state.lamps = true
        guard try render() == kitchen else { throw HomeCheckError.failed("kitchen recovery") }
        walk.state.player = [0.35,0,-3.96]
        walk.state.yaw = 2.46
        walk.state.pitch = -0.21
        captures.append(("lounge",try render()))
        walk.state.player = [-2.13,3.4,-3.76]
        walk.state.yaw = -2.46
        let suite = try render()
        captures.append(("suite",suite))
        // Compare only local visibility. Sun shadows and CPU bounce retain the
        // same boxes on both sides of this control.
        let savedState = walk.state
        walk.state.weather = 2
        for (name, position, yaw) in [("ground", HomePoint(0, 0, 0), Float(0)),
                                      ("upper", HomePoint(-2.13, 3.4, -3.76), Float(-2.46))] {
            walk.state.player = position
            walk.state.yaw = yaw
            walk.state.pitch = -0.21
            localLightShadows = false
            guard let off = snapshot(16/9, 1), off.sunBlockers.count <= SceneSunBlocker.maximumCount,
                  off.sunBlockers.allSatisfy({ !$0.occludesLocalLights }) else {
                throw HomeCheckError.failed("local-shadow default")
            }
            let before = try render()
            localLightShadows = true
            guard let on = snapshot(16/9, 2), on.sunBlockers.count == off.sunBlockers.count,
                  on.sunBlockers.filter(\.occludesLocalLights).count == 2 else {
                throw HomeCheckError.failed("local-shadow box budget")
            }
            let after = try render()
            guard after != before else { throw HomeCheckError.failed("local-shadow control \(name)") }
            walk.state.lamps = false
            let noLamp = try render(indirect: false, deckSky: false)
            localLightShadows = false
            guard try render(indirect: false, deckSky: false) == noLamp else {
                throw HomeCheckError.failed("local-shadow no-light control \(name)")
            }
            walk.state.lamps = true
            guard try render() == before else { throw HomeCheckError.failed("local-shadow recovery \(name)") }
            captures.append(("local-shadow-\(name)-off", before))
            captures.append(("local-shadow-\(name)-on", after))
        }
        if measureLocalShadows {
            walk.state.player = [0, 0, 0]
            walk.state.yaw = 0
            walk.state.pitch = -0.21
            var offGPU: [Double] = [], onGPU: [Double] = []
            for iteration in 0..<35 {
                let order = iteration.isMultiple(of: 2) ? [false, true] : [true, false]
                for enabled in order {
                    localLightShadows = enabled
                    recordGPU = iteration >= 5
                    timedGPU.removeAll(keepingCapacity: true)
                    _ = try render()
                    if recordGPU {
                        guard let time = timedGPU.first else { throw HomeCheckError.failed("local-shadow timing") }
                        if enabled { onGPU.append(time) } else { offGPU.append(time) }
                    }
                }
            }
            recordGPU = false
            localLightShadows = false
            guard let offStats = FrameStatistics(milliseconds: offGPU),
                  let onStats = FrameStatistics(milliseconds: onGPU) else { throw HomeCheckError.failed("local-shadow statistics") }
            let budgetPassed = onStats.p95Milliseconds <= 33.34 && onStats.p95Milliseconds <= offStats.p95Milliseconds * 1.2
            print("House local-shadow offscreen \(width)x\(height) warmup=5 samples=30 GPU including readback p95 ms off=\(offStats.p95Milliseconds) on=\(onStats.p95Milliseconds) diagnostic=\(budgetPassed ? "within-budget" : "over-budget")")
        }
        walk.state = savedState
        walk.state.lamps = false
        guard try render() != suite else { throw HomeCheckError.failed("reading lights") }
        walk.state = HomeState()
        walk.state.rear = true
        let open = try render()
        guard open != initial else { throw HomeCheckError.failed("door unchanged") }
        captures.append(("open",open))
        walk.state.player = [0,0,-6.4]
        walk.state.pitch = -0.36
        let deck = try render()
        captures.append(("deck",deck))
        try walk.update([.focus(true)],time:0)
        for i in 1...9 { try walk.update([],time:Double(i)/60) }
        guard try render() != deck else { throw HomeCheckError.failed("stationary pool") }
        try walk.update([.key(15,down:true),.key(15,down:false)],time:0.2)
        walk.state.player = [0,0,-6.4]
        walk.state.pitch = -0.36
        walk.state.rear = true
        walk.state.weather = 1
        guard snapshot(16/9,1)?.rain != nil else { throw HomeCheckError.failed("rain") }
        captures.append(("rain",try render()))
        walk.state.weather = 2
        let night = try render()
        walk.state.lamps = false
        guard try render() != night else { throw HomeCheckError.failed("lights") }
        captures.append(("night",night))
        walk.state = HomeState()
        walk.state.player = [0,0,13.8]
        walk.state.pitch = 0.23
        let garden = try render()
        guard try render(skyLighting:false) != garden, try render(shadows:false) != garden, try render(windows:false) != garden,
              try render() == garden else { throw HomeCheckError.failed("front sky, shadow or glazing control") }
        guard try render(grasses:false) != garden, try render(reflectedSky:false) != garden,
              try render() == garden else { throw HomeCheckError.failed("border or reflected sky recovery") }
        guard try render(distantPalmsOnly:true) != garden, try render() == garden
        else { throw HomeCheckError.failed("palm detail or recovery") }
        guard try render(plants:false) != garden, try render(indirect:false) != garden,
              try render() == garden else { throw HomeCheckError.failed("front planter or bounce") }
        captures.append(("garden",garden))
        walk.state.weather = 2
        captures.append(("evening",try render()))
        walk.state = HomeState()
        walk.state.player = [-3.4,0.66,17.9]
        walk.state.yaw = atan2(Float(3.4),12.5)
        walk.state.pitch = 0.113
        let approach = try render()
        guard try render(neighborhood:false) != approach, try render() == approach else {
            throw HomeCheckError.failed("street visibility or recovery")
        }
        captures.append(("approach",approach))
        walk.state.player = [1.32,0,14.44]
        walk.state.yaw = atan2(Float(2.78),3.84)
        walk.state.pitch = -0.17
        let parking = try render()
        guard walk.destination(from:[4.1,0,13.2],to:[4.1,0,13]) == nil,
              walk.destination(from:[2.5,0,11],to:[2.5,0,10.95]) != nil,
              try render(vehicleGlass:false) != parking, try render(cabin:false) != parking,
              try render(parked:false) != parking, try render(succulents:false) != parking,
              try render() == parking else { throw HomeCheckError.failed("parking collision or recovery") }
        captures.append(("parking",parking))
        walk.state.player = [2.5,0,10.6]
        let outside = try render()
        let toggle: [ActionInputEvent] = [.key(14,down:true),.key(14,down:false)]
        try walk.update([.focus(true)] + toggle,time:0)
        let seated = try render()
        guard walk.seatLook != nil, seated != outside else { throw HomeCheckError.failed("seat camera") }
        captures.append(("cockpit",seated))
        try walk.update([.key(123,down:true)],time:0)
        for i in 1...31 { try walk.update([],time:Double(i)/60) }
        try walk.update([.key(123,down:false)],time:31.0/60)
        let passenger = try render()
        guard passenger != seated else { throw HomeCheckError.failed("passenger look") }
        captures.append(("passenger",passenger))
        try walk.update(toggle,time:31.0/60)
        guard walk.seatLook == nil, walk.state.player == [2.5,0,10.6] else { throw HomeCheckError.failed("seat exit") }
        try walk.update([.key(15,down:true),.key(15,down:false)],time:0.6)
        walk.state.player = [0,0,13.8]
        walk.state.yaw = .pi
        walk.state.pitch = 0.04
        let street = try render()
        guard try render(neighborhood:false) != street, try render() == street else {
            throw HomeCheckError.failed("gate visibility or recovery")
        }
        captures.append(("street",street))
        walk.state = HomeState()
        walk.state.thirdPerson = true
        captures.append(("hero",try render()))
        walk.state = HomeState()
        walk.state.player = [2.2,0,-9.4]
        walk.state.yaw = .pi
        walk.state.pitch = -0.23
        captures.append(("partner",try render()))
        walk.state.female = true
        captures.append(("partnerSwap",try render()))
        walk.state.player = [2.2,0,-7.3]
        for female in [false,true] {
            walk.state.female = !female
            walk.state.pitch = female ? -0.13 : 0.065
            let face = try render()
            let shaded = try render(deckSky:false)
            let direct = try render(floorReturns:false)
            // Central cheek/nose region of each fixed portrait. Hold the sky,
            // reflection panels, primary lamps and geometry constant.
            var changed = 0
            var skyPixels = 0
            let radius = height / 20
            for y in (height/2-radius)..<(height/2+radius) {
                for x in (width/2-radius)..<(width/2+radius) {
                    let i = 4*(y*width+x)
                    if (0..<3).contains(where: { Int(face[i+$0])-Int(shaded[i+$0]) >= 2 }) {
                        skyPixels += 1
                    }
                    if (0..<3).contains(where: { abs(Int(face[i+$0])-Int(direct[i+$0])) >= 2 }) {
                        changed += 1
                    }
                }
            }
            print("Portrait floor return: \(changed)/\(4*radius*radius) pixels")
            print("Portrait deck sky: \(skyPixels)/\(4*radius*radius) pixels")
            guard skyPixels >= radius*radius else { throw HomeCheckError.failed("deck sky") }
            guard changed >= radius*radius, try render() == face else {
                throw HomeCheckError.failed("portrait bounce recovery")
            }
            captures.append((female ? "portraitF" : "portraitM",face))
            let neutral = walk.state
            try walk.update([.key(14,down:true),.key(14,down:false)],time:1)
            let smile = try render()
            let held = try render(expression:false)
            // Compare the lower face with the same hand and head transform.
            // A changed background or waving arm cannot satisfy this control.
            var expressive = 0
            for y in height/2..<(height/2 + 2*radius) {
                for x in (width/2-radius)..<(width/2+radius) {
                    let i = 4*(y*width+x)
                    if (0..<3).contains(where: { abs(Int(smile[i+$0])-Int(held[i+$0])) >= 2 }) {
                        expressive += 1
                    }
                }
            }
            print("Greeting lower face: \(expressive)/\(4*radius*radius) pixels")
            guard walk.wave > 0, smile != face, expressive >= radius*radius/5,
                  try render() == smile else { throw HomeCheckError.failed("greeting") }
            captures.append((female ? "smileF" : "smileM",smile))
            try walk.update([.key(15,down:true),.key(15,down:false)],time:1)
            walk.state = neutral
            guard try render() == face else { throw HomeCheckError.failed("greeting recovery") }
        }
        walk.state = HomeState()
        let reset = try render()
        if let byte = initial.indices.first(where: { initial[$0] != reset[$0] }) {
            throw HomeCheckError.failed("reset image at \(byte/4%width),\(byte/4/width)")
        }
        let start = ContinuousClock.now
        for i in 0..<12 {
            walk.state.yaw = Float(i)*0.012
            _ = try render()
        }
        print("House logical renderer resources: \(renderer.logicalResourceByteCount) bytes")
        print("\(renderer.device.name) \(width)x\(height) raster, 12 pan frames with synchronous readback \(start.duration(to:.now)), \(meshes.count) meshes.")
        walk.state = HomeState()
        walk.state.player = [0,0,-14.36]
        walk.state.yaw = .pi
        walk.state.pitch = 0.12
        let pool = try render()
        guard try render(plants:false) != pool, try render(indirect:false) != pool,
              try render() == pool else { throw HomeCheckError.failed("rear planter or bounce") }
        captures.append(("pool",pool))
        try writeWeatherCaptures(captures,width:width,height:height)
        guard let scene = snapshot(16/9,1,backdrop:false) else { throw HomeCheckError.failed("trace view") }
        let ids = Set(scene.instances.map(\.meshIdentifier))
        let tracer = try SceneTraceRenderer(device: renderer.device, meshes: meshes.filter { ids.contains($0.identifier) },
            width: width,height: height,native4K: uhd,extendedGeometry: true)
        if !uhd {
            // Reproject a moving view through the same bounded trace path.
            walk.state.player = [0,0,13.8]
            walk.state.yaw = 0
            walk.state.pitch = 0.23
            var last: SceneTraceRenderer.Result?
            for i in 0..<6 {
                walk.state.player.x += 0.045
                guard let moved = snapshot(16/9,UInt64(i+1),backdrop:false) else { throw HomeCheckError.failed("front view") }
                let result = try tracer.render(moved,viewID:id,cameraCutEpoch: 0,seed:UInt32(i),spatialFilter:true,
                    secondBounce:true,stableReflections:true,glazing:true,edgeAntialiasing:true,denoiseReflections:true)
                if i > 0 {
                    guard result.history == .framesCompatible, result.pixels.contains(where: { $0.w > 1 }),
                          result.pixels.contains(where: { $0.w == 1 })
                    else { throw HomeCheckError.failed("moving view lost history or failed to reject") }
                }
                last = result
            }
            guard let last else { throw HomeCheckError.failed("empty front trace") }
            try writeWeatherCaptures([("frontTrace",traceDisplay(last))],width:width,height:height)
            walk.state.player = [0,0,-14.36]
            walk.state.yaw = .pi
            walk.state.pitch = 0.12
        }
        let then = ContinuousClock.now
        func sample(_ scene: RenderSceneSnapshot,_ seed: UInt32) throws -> SceneTraceRenderer.Result {
            try tracer.render(scene,viewID:id,cameraCutEpoch:1,seed:seed,spatialFilter:true,
            secondBounce:true,stableReflections:true,glazing:true,edgeAntialiasing:true,denoiseReflections:true)
        }
        var image = try sample(scene,0)
        if !uhd && image.history != .currentFrameOnly(.cameraCut) {
            throw HomeCheckError.failed("front-to-pool camera cut")
        }
        for i in 1..<16 {
            guard let still = snapshot(16/9,UInt64(i+1),backdrop:false) else { throw HomeCheckError.failed("trace") }
            image = try sample(still,UInt32(i))
            guard image.history == .framesCompatible else { throw HomeCheckError.failed("history") }
        }
        guard image.pixels.filter({ $0.w >= 12 }).count > width*height/2
        else { throw HomeCheckError.failed("insufficient samples") }
        print("Native trace, \(image.triangles) triangles, 16 frames with readback \(then.duration(to:.now)).")
        guard image.pixels.count == width*height,
              image.pixels.allSatisfy({ $0.x.isFinite && $0.y.isFinite && $0.z.isFinite && min($0.x,$0.y,$0.z)>=0 })
        else { throw HomeCheckError.failed("trace pixels") }
        try writeWeatherCaptures([("poolTrace",traceDisplay(image))],width:width,height:height)
        // Match the raster target's SDR transfer separately from the filmic reference.
        try writeWeatherCaptures([("poolTraceSRGB",traceDisplay(image, filmic: false))],width:width,height:height)
    }
}
