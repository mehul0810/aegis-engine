import AegisCore
import AegisMetal
import AegisPlatform
import Foundation
import Metal

/// Two independently staged lab actors. The renderers own separate queues,
/// so finish the first pass before loading its color and depth for the peer.
@MainActor
enum RigWardrobeCheck {
    struct Result: Encodable {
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

        @MainActor
        init(tall: Bool, device: any MTLDevice, budget: ResourceResidencyBudget) throws {
            let lab = try RigPlayback(slow: false, curb: false, warm: false, fixed: false, course: .level,
                volume: true, longLegs: tall, weightShift: false, doubleSupport: false, reaction: false,
                study: true, portrait: false, performance: true, phonemes: true, secondary: true, surfaces: true,
                lighting: nil, social: false, diffusion: false)
            playback = lab
            session = NativeStreetSceneSession(scene: try lab.scene())
            renderer = try StreetRenderer(device: device, color: ToneMapPass.outputFormat, layout: RigLab.layout,
                pointLight: lab.light, meshTable: lab.table, skin: lab.skin.withResidencyBudget(budget))
        }

        @MainActor
        func step() throws {
            guard session.advance(.init(elapsedSeconds: RigMotion.delta)) == .updated,
                  playback.displayed.surfaces?.report?.outcome == .simulated else {
                throw RenderError.badCommand("Wardrobe actor lost its simulated pose")
            }
        }

        @MainActor
        func prepareFieldJacket(_ budget: ResourceResidencyBudget) throws -> StreetRenderer {
            let binding = try RigFigure.fieldJacket(playback.skin.binding)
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

    static func run() async throws -> Result {
        let mib = 1024*1024
        guard let limits = ResourceResidencyBudgetLimits(maximumDecodePeakEstimatedBytes: 0,
            maximumStagingEstimatedBytes: mib/2, maximumResidentEstimatedBytes: 3*mib,
            maximumInFlightRetirementEstimatedBytes: 0, maximumTotalEstimatedBytes: 4*mib,
            maximumTotalLogicalBytes: 4*mib, maximumLiveLeaseCount: 5) else { throw RenderError.resources }
        let budget = ResourceResidencyBudget(limits: limits)
        var result = try autoreleasepool { try play(budget) }
        guard let end = try await budget.waitForDrain(timeout: .seconds(2)), end.liveLeaseCount == 0,
              end.currentEstimatedByteCount == 0 else { throw RenderError.badCommand("Wardrobe rings did not drain") }
        result.drainedBytes = end.currentEstimatedByteCount
        result.peakSkinBytes = end.peakEstimatedByteCount
        return result
    }

    private static func play(_ budget: ResourceResidencyBudget) throws -> Result {
        guard let device = MTLCreateSystemDefaultDevice(),
              let plan = OffscreenFramePlan(width: 640, height: 360, maximumBufferBytes: device.maxBufferLength,
                                            budgetBytes: 8*1024*1024, hdr: false),
              plan.readbackBytes == 640*360*4 else { throw RenderError.resources }
        let frame = try StreetOffscreenBindings.allocate(plan: plan, device: device)
        let lead = try autoreleasepool { try Actor(tall: false, device: device, budget: budget) }
        let peer = try autoreleasepool { try Actor(tall: true, device: device, budget: budget) }
        var result = Result()
        let baseline = budget.snapshot
        guard baseline.liveLeaseCount == 2 else { throw RenderError.resources }
        for _ in 0..<24 { try peer.step() }

        // The single-actor handle would occupy the peer's walking lane.
        guard let floor = BoxSceneSnapshot.Box(center: [0,-0.05,0], size: [20,0.1,20], linearColor: [0.24,0.27,0.30]),
              let wall = BoxSceneSnapshot.Box(center: [0,2.5,-2], size: [16,7,0.1], linearColor: [0.16,0.21,0.26])
        else { throw RenderError.resources }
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
        for tick in 1...144 {
            try lead.step()
            try peer.step()
            guard lead.playback.displayed.tick == tick, peer.playback.displayed.tick == tick+24 else {
                throw RenderError.badCommand("Wardrobe playback cadence mismatch")
            }
            let pixels = try draw()
            if tick == 144 { last = pixels }
            if tick != 96 { continue }
            before = pixels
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
                _ = try lead.prepareFieldJacket(budget)
                throw RenderError.badCommand("Jacket admitted under staging pressure")
            } catch ResourceResidencyBudgetError.phaseBudgetExceeded(phase: .staging, requiredEstimatedByteCount: _, limit: _) {
                result.rejected = true
            }
            guard budget.snapshot.liveLeaseCount == 2, try draw() == before else {
                throw RenderError.badCommand("Rejected jacket disturbed a live actor")
            }
            try autoreleasepool {
                let ready = try lead.prepareFieldJacket(budget)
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
            let delta = changes(before,after)
            result.changedPixels = delta[0]
            result.peerChanges = delta[1]
        }
        result.ticks = [lead.playback.displayed.tick,peer.playback.displayed.tick]
        result.movingPixels = changes(after,last)
        let active = withExtendedLifetime((lead,peer)) { budget.snapshot }
        guard result.changedPixels > 500, result.peerChanges == 0, (result.movingPixels.min() ?? 0) > 500,
              active.liveLeaseCount == 2, active.currentEstimatedByteCount == baseline.currentEstimatedByteCount
        else { throw RenderError.badCommand("Wardrobe mismatch: \(result), \(active.liveLeaseCount) leases, \(active.currentEstimatedByteCount) bytes") }
        try writeWeatherCaptures([("work",before),("field",after),("walking",last)], width: 640, height: 360)
        return result
    }
}
