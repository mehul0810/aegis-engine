import AegisAssets
import AegisCore
import AegisMetal
import Foundation
import Metal
import simd

/// Share the same actor pool and camera path between the viewer and CLI.
/// Distinct subjects reuse at most four immutable renderer/rig pairs. Each
/// subject finishes its serial deformation before reusing a pair.
@MainActor
final class CharacterLabSession {
    typealias Failure = CharacterLabAsset.Failure
    let exchange: Bool
    let scenario: CharacterLabScenario
    let labs: [CharacterLab]
    private(set) var attention = [[CharacterLabAttention.Frame]]()
    private var cueTick: Int?
    private var focusHeights: SIMD3<Float>?
    let count: Int
    let replay: [Skeleton.Pose]
    let ledger: ResourceResidencyBudget
    var hero: CharacterLab { labs[0] }
    private var load = AdaptiveDetail()
    private let policy = CharacterFidelity(closeMetres: 3, farMetres: 7)!
    private var cache = [Int: [Int: (clearance: Float, pose: Skeleton.Pose)]]()
    private(set) var lastGPU: Double?
    private(set) var lastCPU = 0.0
    private(set) var lastDraws = 0
    private(set) var tiers = [String: Int]()
    private(set) var lastPose: Skeleton.Pose?

    static func budget() -> ResourceResidencyBudget {
        let bytes = 512 << 20
        return ResourceResidencyBudget(limits: ResourceResidencyBudgetLimits(
            maximumDecodePeakEstimatedBytes: 0, maximumStagingEstimatedBytes: bytes,
            maximumResidentEstimatedBytes: bytes, maximumInFlightRetirementEstimatedBytes: bytes,
            maximumTotalEstimatedBytes: bytes, maximumTotalLogicalBytes: bytes, maximumLiveLeaseCount: 256)!)
    }

    /// A single portrait renderer shares the immutable source and pressure
    /// ledger. It never edits the actor being played, even on a failed cast.
    init(portraitsOf source: CharacterLabSession) throws {
        ledger = source.ledger
        scenario = .portrait
        count = 1
        exchange = false
        replay = []
        labs = [try CharacterLab(pack: source.hero.pack, scenario: .portrait, ledger: source.ledger,
                                 lashCoverage: source.hero.lashCoverage)]
    }

    init(url: URL, scenario: CharacterLabScenario, count requested: Int? = nil,
         ledger: ResourceResidencyBudget, save: CharacterLabAsset.SaveMode = .memory,
         replacing prior: CharacterLabSession? = nil, exchange: Bool = false,
         lashCoverage: Bool = false) throws {
        guard !exchange || (scenario == .conversation && prior == nil) else { throw Failure.invalidPack }
        self.exchange = exchange
        let n = requested ?? (scenario == .population ? 4 : scenario == .conversation ? 3 : 1)
        guard scenario == .population ? [4,16,32,64].contains(n) : n == (scenario == .conversation ? 3 : 1)
        else { throw Failure.invalidPack }
        // Conversation and population use the same extended rig. Reuse a
        // resident renderer only after checking the selected bytes again.
        func load(_ source: URL, handle: Bool = false) throws -> CharacterLab {
            let pack = try CharacterAssetPack(url: source)
            if let prior, prior.ledger === ledger, prior.count > 1, n > 1,
               let resident = prior.labs.first(where: {
                   $0.pack.sha256 == pack.sha256 && ($0.design.neutral || (source == url && $0 === prior.hero))
               }) {
                return resident
            }
            return try CharacterLab(pack: pack, scenario: scenario, ledger: ledger, handle: handle,
                                    lashCoverage: prior?.hero.lashCoverage ?? lashCoverage)
        }
        let first = try load(url)
        var models = [first]
        if n > 1 {
            let directory = url.deletingLastPathComponent()
            let codes = ["M00", "F00", "M01", "M00-alt"]
            for code in codes where code != url.deletingPathExtension().lastPathComponent && models.count < min(4,n) {
                let candidate = directory.appendingPathComponent(code + ".acl")
                if (code.hasSuffix("-alt") || (first.model.detailed && code == "M01")) && !FileManager.default.fileExists(atPath: candidate.path) { continue }
                let item = try load(candidate, handle: exchange && models.count == 1)
                guard item.model.name == String(code.prefix(3)), item.model.detailed == first.model.detailed,
                      item.renderer.device.registryID == first.renderer.device.registryID
                else { throw Failure.invalidPack }
                models.append(item)
            }
        }
        guard !exchange || models.count == 3 else { throw Failure.invalidPack }
        self.ledger = ledger
        self.scenario = scenario
        count = n
        labs = models
        replay = scenario == .replay ? try first.model.replay(save) : []
        try updateFocus(cue: cueTick)
    }

    // A custom fit can change after a renderer is reused. Refresh the
    // bounded attention loop only when an actual eye height changes.
    func cueDistraction(at tick: Int?) throws {
        guard scenario == .conversation, tick.map({ (0..<96).contains($0) }) ?? true else {
            throw Failure.invalidPose
        }
        try updateFocus(cue: tick)
    }

    private func updateFocus(cue: Int?) throws {
        guard scenario == .conversation else { return }
        var heights = SIMD3<Float>.zero
        for i in 0..<3 {
            let lab = labs[i % labs.count]
            let eye = lab.model.joints[11]
            heights[i] = (lab.sculpt?.move(eye, hair: false) ?? eye).y * lab.heightScale
        }
        guard heights != focusHeights || cue != cueTick else { return }
        let next = CharacterLabAttention.bake(eyeHeightsCM: heights, cueTick: cue)
        guard next.count == 3, next.allSatisfy({ $0.count == 96 }) else { throw Failure.invalidPose }
        cueTick = cue
        attention = next
        focusHeights = heights
    }

    private func placement(_ index: Int, aspect: Float, light: CharacterLabLight, tick: Int, yaw: Float) -> CharacterLabShot {
        var shot = CharacterLabShot()
        shot.light = light
        if scenario == .environment { shot.wetness = CharacterLabAsset.performanceWetness(tick: tick) }
        guard count > 1 else { return shot }
        shot.ensemble = true
        shot.population = scenario == .population
        shot.stage = index == 0
        if scenario == .conversation {
            shot.placement = CharacterLabAsset.conversationPlacement(index)
            shot.heading = CharacterLabAttention.heading(index)
            shot.target = [0,1.34,0]
            shot.eyeOffset = [0,0.28,max(2.4, 4.0/aspect)]
        } else {
            let columns = count > 16 ? 8 : 4
            let row = index / columns
            let offset = Float(index % columns) - Float(columns - 1) / 2
            shot.placement = [(offset + (row % 2 == 1 ? 0.22 : -0.22)) * 0.96, 0, -Float(row) * 1.1]
            shot.heading = 0.24 * sin(Float(index) * 3.4)
            let rows = Float(count / columns)
            shot.target = [0,0.96,-(rows-1)*0.55]
            shot.eyeOffset = [0, 0.6 + (rows-1)*0.9, max(4, Float(columns)*1.95/aspect + (rows-1)*0.5)]
        }
        shot.eyeOffset = simd_quatf(angle: yaw, axis: [0,1,0]).act(shot.eyeOffset)
        return shot
    }

    // Avoid interpolating a partially closed lid into the open frames on
    // either side of the blink. The cache still holds at most two keys.
    static func requiresBlinkKey(tick: Int, index: Int, timing: CharacterFidelity.Sample) -> Bool {
        func blinking(_ t: Int) -> Bool { CharacterLabAsset.eyelidClosure((t + index * 17) % 96) > 0 }
        return blinking(tick) || blinking(Int(timing.firstTick)) || blinking(Int(timing.lastTick))
    }

    private func sample(lab: CharacterLab, tick: Int, index: Int, shot: CharacterLabShot) throws -> Skeleton.Pose {
        let model = lab.model
        let clearance = lab.sculpt?.swingAllowance ?? 0
        switch scenario {
        case .movement, .anatomy, .interaction, .recovery:
            return try model.motorPose(tick: tick, scenario: scenario, swingAllowance: clearance)
        case .conversation, .environment:
            return try model.performancePose(tick: tick, actor: index, scenario: scenario,
                                             attention: attention, swingAllowance: clearance)
        case .population:
            let distance = Double(simd_distance(shot.placement, (shot.target ?? .zero) + shot.eyeOffset))
            let observation = SimulationRelevance(id: UInt64(index+1), critical: index == 0, visible: true,
                distance: distance, predictedDistance: distance, lastDetailTick: nil)
            guard let timing = policy.sample(observation, tick: UInt64(tick), lastTick: 95, load: load.tier)
            else { throw Failure.invalidPose }
            tiers[timing.tier.rawValue, default: 0] += 1
            func key(_ tick: Int) throws -> Skeleton.Pose {
                if let entry = cache[index]?[tick], entry.clearance == clearance { return entry.pose }
                let pose = try model.performancePose(tick: tick, actor: index, scenario: scenario,
                                                     swingAllowance: clearance)
                if (cache[index]?.count ?? 0) >= 2 { cache[index] = [:] }
                cache[index, default: [:]][tick] = (clearance, pose)
                return pose
            }
            if Self.requiresBlinkKey(tick: tick, index: index, timing: timing) { return try key(tick) }
            let a = try key(Int(timing.firstTick))
            if timing.firstTick == timing.lastTick { return a }
            guard let pose = try model.rig.blendedPose(from: a, to: key(Int(timing.lastTick)), weight: timing.blend)
            else { throw Failure.invalidPose }
            return pose
        case .replay:
            // The baked take retains its recorded wrist targets.
            return replay[tick]
        default: return try model.pose(tick: tick, swingAllowance: clearance)
        }
    }

    func draw(tick: Int, yaw: Float, light: CharacterLabLight, portrait: Bool,
              hand: Bool = false, detail: CharacterLab.Detail? = nil, smoothMotion: Bool = false,
              pass: MTLRenderPassDescriptor,
              finish: (SceneSnapshotFrame) throws -> Void) throws {
        guard (0..<(exchange ? 720 : 96)).contains(tick), let target = pass.colorAttachments[0].texture else { throw Failure.invalidCapture }
        try updateFocus(cue: cueTick)
        let aspect = Float(target.width) / Float(target.height)
        var gpu = 0.0, available = true, draws = 0, cpu = 0.0
        // One shared colour/depth pair for the entire conversation. Resolve
        // only after the last speaker so earlier actors still occlude it.
        let high = scenario == .conversation && labs.allSatisfy({ $0.renderer.canResolvePortrait })
            ? hero.samplingPass(target) : nil
        let destination = high ?? pass
        tiers.removeAll(keepingCapacity: true)
        for index in 0..<count {
            let lab = labs[index % labs.count]
            var shot = placement(index, aspect: aspect, light: light, tick: tick, yaw: yaw)
            if exchange {
                // The studio normally curves upward at z = -1 m. Keep the
                // approach at -1.5 m and the full shoe length on its flat floor.
                shot.sweepScale = 2.25
                shot.target = [0, 0.99, 0]
                shot.eyeOffset = [0, 0.21, 4.18 + 1.5 * CharacterLabExchange.ramp(tick, 572, 672)]
            }
            if scenario == .conversation && portrait {
                // Use the same camera for every draw in the shared depth buffer.
                guard let focusHeights else { throw Failure.invalidPose }
                shot.target = [0, focusHeights.y / 100 - 0.045, 0.06]
                shot.eyeOffset = [0, 0.01, 0.91]
            }
            let start = ProcessInfo.processInfo.systemUptime
            let social = try sample(lab: lab, tick: tick % 96, index: index, shot: shot)
            let pose = exchange && index == 1
                ? try CharacterLabExchange.pose(lab.model, tick: tick, social: social) : social
            cpu += (ProcessInfo.processInfo.systemUptime - start) * 1000
            if index == 0 { lastPose = pose }
            destination.colorAttachments[0].loadAction = index == 0 ? .clear : .load
            destination.depthAttachment.loadAction = index == 0 ? .clear : .load
            destination.depthAttachment.storeAction = index == count-1 ? .dontCare : .store
            try lab.draw(tick: tick, portrait: portrait, yaw: yaw, hand: hand, detail: detail,
                         pose: pose, shot: shot, filter: smoothMotion && count == 1 ? .gaussian : .box, allowSingleSample: true,
                         pass: pass, sharedPass: high, last: index == count-1) { frame in
                if index == count - 1 { try finish(frame) }
            }
            if let ms = lab.gpuMS { gpu += ms } else { available = false }
            draws += lab.submittedDraws
        }
        lastCPU = cpu
        lastGPU = available ? gpu : nil
        lastDraws = draws
        load.observe(gpuMS: lastGPU, budgetMS: 1000.0/30, atResolutionFloor: true,
                     underPressure: false, allowRecovery: true)
    }
}
