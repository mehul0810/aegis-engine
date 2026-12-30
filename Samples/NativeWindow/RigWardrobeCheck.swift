import AegisCore
import AegisMetal
import AegisPlatform
import Foundation
import Metal

/// Two independently staged lab actors. The renderers own separate queues,
/// so finish the first pass before loading its color and depth for the peer.
@MainActor
enum RigWardrobeCheck {
    struct Timing: Encodable {
        let actors, samples, residentBytes: Int
        let simulationMS, paletteCopyMS: [Double]

        init(actors: Int, resident: Int, simulation: [Double], copy: [Double]) throws {
            guard !simulation.isEmpty, copy.count == simulation.count else { throw RenderError.resources }
            func tails(_ samples: [Double]) -> [Double] {
                let sorted = samples.sorted()
                return [95,99].map { sorted[($0*sorted.count+99)/100-1] }
            }
            self.actors = actors
            samples = copy.count
            residentBytes = resident
            simulationMS = tails(simulation)
            paletteCopyMS = tails(copy)
        }
    }

    struct Result: Encodable {
        var cost = [Timing]()
        var hemChecks = 0
        var shapePixels = 0, extraVertices = 0, extraIndices = 0
        var ticks = [Int]()
        var changedPixels = 0, peerChanges = 0, oldFrameChanges = 0, peerPosePixels = 0
        var movingPixels = [Int]()
        var rejected = false, swappedWhilePending = false
        var overlappingSkinBytes = 0, peakSkinBytes = 0, drainedBytes = 0
    }

    private final class Actor {
        let playback: RigPlayback
        let session: NativeStreetSceneSession
        var renderer: StreetRenderer
        let tailored: Bool

        @MainActor
        init(tall: Bool, tailored: Bool, device: any MTLDevice, budget: ResourceResidencyBudget) throws {
            let lab = try RigPlayback(slow: false, curb: false, warm: false, fixed: false, course: .level,
                volume: true, longLegs: tall, weightShift: false, doubleSupport: false, reaction: false,
                study: true, portrait: false, performance: true, phonemes: true, secondary: true, surfaces: true, tailored: tailored,
                lighting: nil, social: false, diffusion: false)
            self.tailored = tailored
            playback = lab
            session = NativeStreetSceneSession(scene: try lab.scene())
            renderer = try StreetRenderer(device: device, color: ToneMapPass.outputFormat, layout: RigLab.layout,
                pointLight: lab.light, meshTable: lab.table, skin: lab.skin.withResidencyBudget(budget))
        }

        @MainActor
        func step() throws {
            guard session.advance(.init(elapsedSeconds: RigMotion.delta)) == .updated,
                  playback.displayed.surfaces?.report?.outcome == .simulated,
                  !tailored || playback.displayed.surfaces?.tailoring?.report?.outcome == .simulated else {
                throw RenderError.badCommand("Wardrobe actor lost its simulated pose")
            }
        }

        @MainActor
        func prepare(_ binding: SkinBinding, budget: ResourceResidencyBudget) throws -> StreetRenderer {
            guard let table = SceneMeshResourceTable([.init(handle: RigPlayback.handle, mesh: binding.mesh)]),
                  let pose = session.pose, binding.palette(for: pose) != nil else { throw RenderError.resources }
            var skin = StreetMeshSkin(handle: RigPlayback.handle, binding: binding, framesInFlight: 3,
                                      budgetBytes: RigPlayback.ringLimit, deformation: playback.skin.deformation)
            skin.usesSurfaceGradients = true
            skin.fiberMaterial = playback.skin.fiberMaterial
            return try StreetRenderer(device: renderer.queue.device, color: ToneMapPass.outputFormat,
                layout: RigLab.layout, pointLight: playback.light, meshTable: table, skin: skin.withResidencyBudget(budget))
        }
    }

    static func run(tailored: Bool) async throws -> Result {
        let mib = 1024*1024
        guard let limits = ResourceResidencyBudgetLimits(maximumDecodePeakEstimatedBytes: 0,
            maximumStagingEstimatedBytes: mib/2, maximumResidentEstimatedBytes: 3*mib,
            maximumInFlightRetirementEstimatedBytes: 0, maximumTotalEstimatedBytes: 4*mib,
            maximumTotalLogicalBytes: 4*mib, maximumLiveLeaseCount: 5) else { throw RenderError.resources }
        let budget = ResourceResidencyBudget(limits: limits)
        var result = try autoreleasepool { try play(budget, tailored: tailored) }
        guard let end = try await budget.waitForDrain(timeout: .seconds(2)), end.liveLeaseCount == 0,
              end.currentEstimatedByteCount == 0 else { throw RenderError.badCommand("Wardrobe rings did not drain") }
        result.drainedBytes = end.currentEstimatedByteCount
        result.peakSkinBytes = end.peakEstimatedByteCount
        return result
    }

    private static func play(_ budget: ResourceResidencyBudget, tailored: Bool) throws -> Result {
        guard let device = MTLCreateSystemDefaultDevice(),
              let plan = OffscreenFramePlan(width: 640, height: 360, maximumBufferBytes: device.maxBufferLength,
                                            budgetBytes: 8*1024*1024, hdr: false),
              plan.readbackBytes == 640*360*4 else { throw RenderError.resources }
        let frame = try StreetOffscreenBindings.allocate(plan: plan, device: device)
        var result = Result()
        // The single-actor handle would occupy the peer's walking lane.
        guard let floor = BoxSceneSnapshot.Box(center: [0,-0.05,0], size: [20,0.1,20], linearColor: [0.24,0.27,0.30]),
              let wall = BoxSceneSnapshot.Box(center: [0,2.5,-2], size: [16,7,0.1], linearColor: [0.16,0.21,0.26])
        else { throw RenderError.resources }
        // Measure one stream and then two over the same lead ticks. Keep
        // the trial out of the shared ledger during the second measurement.
        func submitSolo(_ actor: Actor) throws {
            try autoreleasepool {
                let cmd = try submit(actor, first: true)
                cmd.waitUntilCompleted()
                guard cmd.status == .completed else { throw RenderError.resources }
            }
        }
        if tailored {
            try autoreleasepool {
                let solo = try Actor(tall: false, tailored: true, device: device, budget: budget)
                solo.renderer.measureSkinUpload()
                var steps = [Double](), copies = [Double]()
                for _ in 1...96 {
                    let start = DispatchTime.now().uptimeNanoseconds
                    try solo.step()
                    steps.append(Double(DispatchTime.now().uptimeNanoseconds-start)/1_000_000)
                    try submitSolo(solo)
                    guard let ms = solo.renderer.skinPaletteCopyMS else { throw RenderError.resources }
                    copies.append(ms)
                }
                result.cost.append(try Timing(actors: 1, resident: withExtendedLifetime(solo) { budget.snapshot.resident.estimatedByteCount },
                                              simulation: steps, copy: copies))
            }
        }
        let lead = try autoreleasepool { try Actor(tall: false, tailored: tailored, device: device, budget: budget) }
        let peer = try autoreleasepool { try Actor(tall: true, tailored: tailored, device: device, budget: budget) }
        var steps = [Double](), copies = [Double]()
        if tailored {
            lead.renderer.measureSkinUpload()
            peer.renderer.measureSkinUpload()
        }
        let baseline = budget.snapshot
        guard baseline.liveLeaseCount == 2 else { throw RenderError.resources }
        for _ in 0..<24 { try peer.step() }

        func submit(_ actor: Actor, first: Bool, gate: (any MTLSharedEvent)? = nil,
                    poseOverride: Skeleton.Pose? = nil) throws -> any MTLCommandBuffer {
            guard let placement = BoxSceneSnapshot.MeshPlacement(translation: [first ? -0.62 : 0.62,0,0],
                                                                  resource: RigPlayback.handle),
                  let scene = BoxSceneSnapshot(eye: [0,1.12,3.46], target: [0,0.93,1],
                      boxes: first ? [floor,wall] : [], meshPlacements: [placement]),
                  let pose = poseOverride ?? actor.session.pose, let cmd = actor.renderer.queue.makeCommandBuffer()
            else { throw RenderError.resources }
            if let gate { cmd.encodeWaitForEvent(gate, value: 1) }
            let pass = frame.makeScenePass()
            if first { pass.depthAttachment.storeAction = .store }
            else {
                pass.colorAttachments[0].loadAction = .load
                pass.depthAttachment.loadAction = .load
            }
            do {
                guard try actor.renderer.encodeSkinned(snapshot: scene, pose: pose, slot: 0,
                    aspect: 640.0 / 360, pass: pass, command: cmd) == .sceneEncoded else { throw RenderError.resources }
                if !first { try frame.encodeReadback(cmd) }
            } catch {
                actor.renderer.abandonUnsubmittedSkin(cmd)
                throw error
            }
            cmd.commit()
            return cmd
        }

        func finish(_ first: any MTLCommandBuffer, peerPose: Skeleton.Pose? = nil) throws -> Data {
            first.waitUntilCompleted()
            guard first.status == .completed else { throw RenderError.resources }
            let second = try submit(peer, first: false, poseOverride: peerPose)
            second.waitUntilCompleted()
            guard second.status == .completed else { throw RenderError.resources }
            return Data(bytes: frame.readback.contents(), count: plan.readbackBytes)
        }

        func changes(_ a: Data, _ b: Data) -> [Int] {
            var counts = [0,0]
            for i in stride(from: 0, to: a.count, by: 4) where a[i] != b[i] || a[i+1] != b[i+1] || a[i+2] != b[i+2] {
                counts[(i/4 % 640)/320] += 1
            }
            return counts
        }

        func draw(peerPose: Skeleton.Pose? = nil) throws -> Data {
            try autoreleasepool { try finish(submit(lead, first: true), peerPose: peerPose) }
        }

        var before = Data(), after = Data(), last = Data()
        let fabric = try RigFigure.fieldJacket(lead.playback.skin.binding)
        let replacement = try tailored ? RigFigure.longCut(fabric) : fabric
        result.extraVertices = replacement.mesh.vertices.count - fabric.mesh.vertices.count
        result.extraIndices = replacement.mesh.indices.count - fabric.mesh.indices.count
        if tailored {
            guard replacement.mesh.vertices.starts(with: fabric.mesh.vertices),
                  replacement.mesh.indices.starts(with: fabric.mesh.indices),
                  replacement.mesh.materials == fabric.mesh.materials,
                  replacement.influences.starts(with: fabric.influences) else { throw RenderError.resources }
            try RigHemCheck.validate(replacement, pose: replacement.skeleton.restPose)
            result.hemChecks += 1
        }
        var sameCut = Data()
        for tick in 1...144 {
            let start = DispatchTime.now().uptimeNanoseconds
            try lead.step()
            try peer.step()
            let update = Double(DispatchTime.now().uptimeNanoseconds-start)/1_000_000
            guard lead.playback.displayed.tick == tick, peer.playback.displayed.tick == tick+24 else {
                throw RenderError.badCommand("Wardrobe playback cadence mismatch")
            }
            if tailored {
                do { try RigHemCheck.validate(replacement, pose: lead.playback.displayed.renderPose) }
                catch { throw RenderError.badCommand("Hem check at tick \(tick): \(error)") }
                result.hemChecks += 1
            }
            let pixels = try draw()
            if tailored && tick <= 96 {
                guard let a = lead.renderer.skinPaletteCopyMS, let b = peer.renderer.skinPaletteCopyMS
                else { throw RenderError.resources }
                steps.append(update)
                copies.append(a+b)
            }
            if tick == 144 { last = pixels }
            if tick != 96 { continue }
            before = pixels
            if tailored {
                result.cost.append(try Timing(actors: 2, resident: baseline.resident.estimatedByteCount,
                                              simulation: steps, copy: copies))
                // A matching dye control isolates the extra geometry.
                sameCut = try autoreleasepool {
                    let old = lead.renderer
                    defer { lead.renderer = old }
                    lead.renderer = try lead.prepare(fabric, budget: budget)
                    return try draw()
                }
            }
            let control = changes(before,try draw(peerPose: peer.playback.initial.renderPose))
            guard control[0] == 0, control[1] > 500 else { throw RenderError.badCommand("Peer pose isolation failed") }
            result.peerPosePixels = control[1]
            // A denied staging reservation must not replace either live ring.
            let limit = 512*1024
            guard let full = ResourceResidencyEstimate(logicalByteCount: limit, estimatedByteCount: limit)
            else { throw RenderError.resources }
            let pressure = try budget.admit(full, to: .staging)
            do {
                defer { _ = budget.release(pressure) }
                _ = try lead.prepare(replacement, budget: budget)
                throw RenderError.badCommand("Jacket admitted under staging pressure")
            } catch ResourceResidencyBudgetError.phaseBudgetExceeded(phase: .staging, requiredEstimatedByteCount: _, limit: _) {
                result.rejected = true
            }
            guard budget.snapshot.liveLeaseCount == 2, try draw() == before else {
                throw RenderError.badCommand("Rejected jacket disturbed a live actor")
            }
            try autoreleasepool {
                let ready = try lead.prepare(replacement, budget: budget)
                guard let gate = device.makeSharedEvent() else { throw RenderError.resources }
                let pending = try submit(lead, first: true, gate: gate)
                lead.renderer = ready
                let overlap = budget.snapshot
                result.overlappingSkinBytes = overlap.resident.estimatedByteCount
                result.swappedWhilePending = pending.status == .committed || pending.status == .scheduled
                gate.signaledValue = 1
                let retired = try finish(pending)
                result.oldFrameChanges = changes(before,retired).reduce(0,+)
                guard result.swappedWhilePending, overlap.liveLeaseCount == 3, retired == before else {
                    throw RenderError.badCommand("Wardrobe swap damaged the pending frame")
                }
            }
            after = try draw()
            if tailored {
                let shape = changes(sameCut,after)
                guard shape[0] > 20, shape[1] == 0, result.extraVertices == 17, result.extraIndices == 96
                else { throw RenderError.badCommand("Jacket cut did not change independently") }
                result.shapePixels = shape[0]
                try writeWeatherCaptures([("fabric",sameCut)], width: 640, height: 360)
            }
            let delta = changes(before,after)
            result.changedPixels = delta[0]
            result.peerChanges = delta[1]
        }
        result.ticks = [lead.playback.displayed.tick,peer.playback.displayed.tick]
        result.movingPixels = changes(after,last)
        let bytesPerVertex = 4 * MemoryLayout<SkinDeformationPass.Vertex>.stride
            + 4 * MemoryLayout<SIMD4<Float>>.stride + MemoryLayout<SIMD4<UInt16>>.stride
            + MemoryLayout<SIMD4<Float>>.stride
        let active = withExtendedLifetime((lead,peer)) { budget.snapshot }
        guard result.changedPixels > 500, result.peerChanges == 0, (result.movingPixels.min() ?? 0) > 500,
              active.liveLeaseCount == 2, active.currentEstimatedByteCount == baseline.currentEstimatedByteCount + bytesPerVertex*result.extraVertices
        else { throw RenderError.badCommand("Wardrobe mismatch: \(result), \(active.liveLeaseCount) leases, \(active.currentEstimatedByteCount) bytes") }
        try writeWeatherCaptures([("work",before),("field",after),("walking",last)], width: 640, height: 360)
        return result
    }
}
