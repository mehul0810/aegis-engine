import AegisCore
import AegisMetal
import AegisPlatform
import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import Metal

extension RegionalDrive {
    enum Stage: String, CaseIterable {
        case approach, driving, handoff, delivered
    }

    /// Live input may include reversing, exiting and re-entering the vehicle.
    /// A handoff stays complete until reset, even after crossing back.
    @MainActor final class Objective {
        let border: Float
        private(set) var stage = Stage.approach
        init(_ border: Int) { self.border = Float(border) }
        func reset() { stage = .approach }

        func update(_ scene: SceneSnapshot) -> String {
            if scene.goalReached { stage = .delivered }
            if stage == .delivered { return "Delivered · R to restart" }
            guard scene.driving else { return "Walk to the car and press E" }
            if scene.car.position.y <= border { stage = .handoff }
            if stage == .handoff { return "District entered · Drive to the green markings" }
            stage = .driving
            return "Cross the amber line to enter the delivery district"
        }
    }

    static func shadows() throws -> StreetDirectionalShadow {
        guard let map = StreetDirectionalShadow(center: [0,0,-8], radius: 8, biasMeters: 0.19,
                                                filtering: .filtered, anchor: .viewTarget, farRadius: 26)
        else { throw Failure.render }
        return map
    }

    @MainActor static func resumeSeed(_ name: String) throws -> ResumeSeed {
        var seed: ResumeSeed?
        _ = try run(["--resume", name], onRestored: { seed = $0 })
        guard let seed else { throw Failure.checkpoint }
        return seed
    }

    @MainActor static func feedback(table: SceneMeshResourceTable, skin: StreetMeshSkin,
                                    state: PlayState, seed: ResumeSeed?) throws -> NativeStreetPresentation {
        var result = NativeStreetPresentation(actorMeshes: table, pedestrianSkin: skin, onStep: state.step,
            pose: { _ in state.motion.pose }, update: state.update, reset: state.reset)
        if let seed {
            guard let checkpoint = NativeStreetInitialCheckpoint(data: seed.checkpoint, contentID: seed.contentID,
                                                                  tick: seed.tick) else { throw Failure.mismatch }
            result = result.withInitialCheckpoint(checkpoint)
        }
        return result
    }

    @MainActor static func play(resuming name: String? = nil) throws {
        let seed = try name.map(resumeSeed)
        let route: (StreetLayout, Int)
        if let seed { route = (seed.layout, seed.border) } else { route = try loadRoute() }
        let (layout, border) = route
        let (table, skin) = try actorSetup(slots: NativeStreetPresentation.skinFrameCount)
        let motion = try CourierMotion(skin.binding.skeleton, start: layout.playerStart)
        let state = try PlayState(border: border, motion: motion, start: layout.playerStart, seed: seed)
        let presentation = try feedback(table: table, skin: skin, state: state, seed: seed)
        guard NativeStreetApp.runReportingStartupFailure(layout: layout, title: "Courier · Esc to close",
                                                         presentation: presentation,
                                                         decoration: try streetscape(border: border),
                                                         directionalShadow: try shadows()) == nil
        else { throw Failure.nativeStartup }
        guard !state.failed else { throw Failure.route }
    }

    struct ResumeCheckReport: Encodable {
        let status = "verified"
        let scope = "offscreen-state-only"
        let initialTick: UInt64
        let finalTick: UInt64
        let owner: UInt64 = 2
        let deliveries: Int = 1
        let fallback: Bool
    }

    /// Exercise the exact game-owned resume state without opening a window.
    @MainActor static func verifyPlayResume(_ name: String) throws {
        let seed = try resumeSeed(name)
        let (layout, border) = (seed.layout, seed.border)
        let (table, skin) = try actorSetup(slots: NativeStreetPresentation.skinFrameCount)
        let motion = try CourierMotion(skin.binding.skeleton, start: layout.playerStart)
        let state = try PlayState(border: border, motion: motion, start: layout.playerStart, seed: seed)
        _ = try feedback(table: table, skin: skin, state: state, seed: seed)
        var sim = StreetSimulation(layout: layout)
        try sim.restoreCheckpoint(seed.checkpoint, contentID: seed.contentID, tick: seed.tick)
        guard sim.snapshot == seed.snapshot, state.world?.tick == seed.tick,
              state.objective.stage == (seed.snapshot.goalReached ? .delivered : .handoff) else { throw Failure.mismatch }
        for _ in seed.tick..<417 {
            if sim.snapshot.goalReached { break }
            let previous = state.world?.tick
            sim.advance(elapsed: StreetSimulation.fixedStep, controls: Controls(throttle: 1), onStep: state.step)
            guard !state.failed, state.world?.tick == previous.map({ $0 + 1 }) else { throw Failure.route }
        }
        guard sim.snapshot.goalReached, let world = state.world, world.delivered,
              world.district.actorStates[1]?.relationships[7] == 1 else { throw Failure.route }
        let finalTick = world.tick
        sim.advance(elapsed: StreetSimulation.fixedStep, controls: Controls(), onStep: state.step)
        guard !state.failed, world.tick == finalTick + 1, world.district.pending.isEmpty,
              world.district.actorStates[1]?.activity == nil,
              world.district.actorStates[1]?.relationships[7] == 1,
              state.update(sim.snapshot).contains("Delivered"), state.objective.stage == .delivered
        else { throw Failure.route }
        let report = ResumeCheckReport(initialTick: seed.tick, finalTick: finalTick, fallback: seed.fallback)
        state.reset()
        guard state.world == nil, state.objective.stage == .approach, !state.failed else { throw Failure.route }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        print(String(decoding: try encoder.encode(report), as: UTF8.self))
    }

    struct RenderReport: Encodable {
        let scope = "offscreen"
        let width: Int
        let height: Int
        let pixelsSHA256: [String: String]
        let strideCheck: StrideCheck
        let resetMatched: Bool
        let route: Report
    }

    enum CycleView: String {
        case rear, front, side, hand

        var eye: SIMD3<Float> {
            switch self {
            case .front: [0,1.05,-2.28]
            case .side: [2.22,1.05,0]
            case .hand: [0.98,1.01,-0.05]
            case .rear: [0,1.05,1.96]
            }
        }
    }

    @MainActor static func renderRoute(_ args: [String]) throws {
        var cycle: CycleView?
        if args.first == "--capture-cycle" {
            guard args.count <= 2, let view = CycleView(rawValue: args.count == 1 ? "rear" : args[1])
            else { throw Failure.usage }
            cycle = view
        }
        let capture = args.first == "--capture-stage"
        guard !capture || (args.count == 2 && (Stage(rawValue: args[1]) != nil || ["stride-left", "stride-right"].contains(args[1]))) else { throw Failure.usage }
        let (layout, border) = try loadRoute()
        let objective = Objective(border)
        var scenes = [SceneSnapshot]()
        var walk = [SceneSnapshot]()
        let route = try run([], onStep: { if !$0.driving { walk.append($0) } }, observe: { scenes.append($0) })
        guard scenes.count == Stage.allCases.count else { throw Failure.route }
        let decoration = try streetscape(border: border)
        let frames = try Frames(layout, decoration: decoration, shadow: shadows())
        let unshadowed = try Frames(layout, decoration: decoration, shadow: nil)
        var hashes = [String: String]()
        let (strideCheck, strideFrame) = try checkStride(walk, frames: frames, unshadowed: unshadowed,
                                                         start: layout.playerStart,
                                                         capture: capture ? args[1] : nil, cycle: cycle)
        frames.renderer.resetCamera()
        var selected = strideFrame
        for (stage, scene) in zip(Stage.allCases, scenes) {
            _ = objective.update(scene)
            guard stage == objective.stage else { throw Failure.route }
            if stage == .driving { frames.renderer.resetCamera() }
            let pixels = try frames.draw(scene)
            hashes[stage.rawValue] = SHA256.hash(data: pixels).map { String(format: "%02x", $0) }.joined()
            if capture && args[1] == stage.rawValue { selected = pixels }
        }
        objective.reset()
        frames.renderer.resetCamera()
        let reset = StreetSimulation(layout: layout).snapshot
        _ = objective.update(reset)
        let pixels = try frames.draw(reset)
        guard objective.stage == .approach, reset == scenes[0], Set(hashes.values).count == scenes.count,
              hashes[Stage.approach.rawValue] == SHA256.hash(data: pixels).map({ String(format: "%02x", $0) }).joined()
        else { throw Failure.render }
        if let selected {
            FileHandle.standardOutput.write(cycle != nil ? selected : try frames.png(selected))
        } else {
            let report = RenderReport(width: frames.width, height: frames.height, pixelsSHA256: hashes,
                                      strideCheck: strideCheck, resetMatched: true, route: route)
            print(String(decoding: try JSONEncoder().encode(report), as: UTF8.self))
        }
    }

    /// Serial, fixed-size inspection only. Interactive frames stay on the native host.
    final class Frames {
        let width = 640, height = 360
        let renderer: StreetRenderer
        let skin: StreetMeshSkin
        let color: any MTLTexture
        let depth: any MTLTexture

        init(_ layout: StreetLayout, decoration: SceneMesh, shadow: StreetDirectionalShadow?) throws {
            guard let device = MTLCreateSystemDefaultDevice() else { throw Failure.render }
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm_srgb,
                width: width, height: height, mipmapped: false)
            descriptor.storageMode = .shared
            descriptor.usage = .renderTarget
            guard let target = device.makeTexture(descriptor: descriptor) else { throw Failure.render }
            descriptor.pixelFormat = StreetRenderer.depthFormat
            descriptor.storageMode = .private
            guard let z = device.makeTexture(descriptor: descriptor) else { throw Failure.render }
            color = target
            depth = z
            let (table, binding) = try RegionalDrive.actorSetup(slots: 1)
            skin = binding
            do { renderer = try StreetRenderer(device: device, color: target.pixelFormat, layout: layout,
                                              decoration: decoration, directionalShadow: shadow,
                                              meshTable: table, skin: binding) }
            catch { throw Failure.render }
        }

        func draw(_ scene: SceneSnapshot, pose: Skeleton.Pose? = nil, view: CycleView = .rear) throws -> Data {
            let pass = MTLRenderPassDescriptor()
            pass.colorAttachments[0].texture = color
            pass.colorAttachments[0].loadAction = .clear
            pass.colorAttachments[0].storeAction = .store
            pass.colorAttachments[0].clearColor = StreetRenderer.sky
            pass.depthAttachment.texture = depth
            pass.depthAttachment.loadAction = .clear
            pass.depthAttachment.storeAction = .dontCare
            pass.depthAttachment.clearDepth = 1
            guard let command = renderer.queue.makeCommandBuffer() else { throw Failure.render }
            let aspect = Float(width) / Float(height)
            let encoded: Bool
            if view != .rear {
                let target: SIMD3<Float> = view == .hand ? [0.33,1.01,-0.05] : [0,0.92,0]
                guard let pose, !scene.driving,
                      let actor = BoxSceneSnapshot.MeshPlacement(translation: .zero, headingRadians: .pi, resource: skin.handle),
                      let snapshot = BoxSceneSnapshot(eye: view.eye * [-1,1,-1], target: target * [-1,1,-1], boxes: [], meshPlacements: [actor]),
                      let result = try? renderer.encodeSkinned(snapshot: snapshot, pose: pose, slot: 0, aspect: aspect,
                                                              pass: pass, command: command) else { throw Failure.render }
                encoded = result == .sceneEncoded
            } else if scene.driving {
                encoded = renderer.encode(scene: scene, aspect: aspect, pass: pass, command: command)
                guard encoded else { throw Failure.render }
            } else {
                let selected = pose ?? skin.binding.skeleton.restPose
                guard let result = try? renderer.encodeSkinned(scene: scene, pose: selected, slot: 0, aspect: aspect,
                                                               pass: pass, command: command) else { throw Failure.render }
                encoded = result == .sceneEncoded
            }
            command.commit()
            command.waitUntilCompleted()
            guard encoded, command.status == .completed else { throw Failure.render }
            var pixels = Data(count: width * height * 4)
            pixels.withUnsafeMutableBytes {
                color.getBytes($0.baseAddress!, bytesPerRow: width * 4,
                               from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
            }
            return pixels
        }

        func png(_ pixels: Data) throws -> Data {
            let output = NSMutableData()
            let format = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue
            guard let provider = CGDataProvider(data: pixels as CFData),
                  let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                      bytesPerRow: width * 4, space: space, bitmapInfo: CGBitmapInfo(rawValue: format),
                      provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent),
                  let destination = CGImageDestinationCreateWithData(output, "public.png" as CFString, 1, nil)
            else { throw Failure.render }
            CGImageDestinationAddImage(destination, image, nil)
            guard CGImageDestinationFinalize(destination) else { throw Failure.render }
            return output as Data
        }
    }
}
