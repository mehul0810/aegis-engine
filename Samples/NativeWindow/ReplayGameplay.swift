import AegisAssets
import AegisCore
import Foundation

/// All checkpoint semantics belong to the lab. Keep one render position per tick,
/// independent of how many subsystems are sampled at that tick.
@MainActor
struct ReplayRouteState {
    private enum Action: Sendable { case right, axis, launch }
    private enum Failure: Error { case invalidRoute }
    private(set) var checkpoints: [ReplayStateCheckpoint] = []
    private(set) var scenes = [ReplayScene]()
    private(set) var positions: [SIMD3<Double>] = []

    static func gameplayTimeline(engineID: [UInt8], assetID: [UInt8]) throws -> ReplayTimeline {
        let input = try ReplayInputBundle(engineID: engineID, assetID: assetID, tickRate: 60,
            tickCount: 60, seed: 0, inputEvents: [
                .controllerConnection(tick: 1, device: 1, connected: true),
                .controllerButton(tick: 2, device: 1, code: 4, down: true),
                .controllerButton(tick: 3, device: 1, code: 4, down: false),
                .controllerConnection(tick: 4, device: 1, connected: false)
            ])
        // Ticks 2 and 3 share a frame. The launch must survive its same-frame release.
        return try ReplayTimeline(input: input, maximumElapsedMicroseconds: 90_000, maximumSteps: 2,
            elapsedMicroseconds: [16_667, 200_000] + Array(repeating: 16_667, count: 57))
    }

    static func play(_ timeline: ReplayTimeline, gameplay: Bool, changeState: Bool) throws -> Self {
        var route = Self()
        if gameplay {
            try route.interact(timeline, missLaunch: changeState)
        } else {
            let bindings = try ActionInput<Action>.Bindings([
                .init(.key(7), to: .right), .init(.controllerAxis(device: 1, code: 0), to: .axis)
            ])
            var position = Int64(timeline.input.seed)
            try timeline.play(bindings: bindings) { tick, _, input in
                position += Int64(((input.values[.right] ?? 0) + (input.values[.axis] ?? 0)) * 2)
                if changeState && tick == 3 { position += 1 }
                route.checkpoints.append(.init(tick: tick, subsystem: "movement", value: position))
                route.positions.append([Double(position) / 8, -0.375, -5.75])
            }
        }
        return route
    }

    private mutating func interact(_ timeline: ReplayTimeline, missLaunch: Bool) throws {
        let bindings = try ActionInput<Action>.Bindings([.init(.controllerButton(device: 1, code: 4), to: .launch)])
        let simulation = try InteractionSimulation()
        let ledger = RouteResidency().ledger
        typealias Window = WorldSectorWindow<UInt64, ContinuityRoute.Sector>
        guard var window = Window(maximumSectors: 1, maximumSectorBytes: 4096, maximumResidentBytes: 4096)
        else { throw Failure.invalidRoute }
        var heard = false
        var reached = false
        try timeline.play(bindings: bindings) { tick, _, input in
            try simulation.stepWithRecovery(launch: !missLaunch && input.edges.contains(.pressed(.launch)))
            let point = simulation.pose.position.meters
            let sector = simulation.cell - 1
            guard simulation.tickCount == UInt64(tick), sector <= 1,
                  let origin = ContinuityRoute.base.offset(by: [Double(sector * 2), -1.25, -5.75]),
                  let location = ContinuityRoute.base.offset(by: point) else { throw Failure.invalidRoute }
            let request = Window.Request(id: sector, origin: origin, residentBytes: 4096, generationID: 1)
            try window.reconcile([request], validate: ContinuityRoute.Sector.matches) { selection in
                let index = Int(selection.id)
                return try ContinuityRoute.sector(RouteResidency.decode(index, ledger: ledger),
                                                  index: index, generation: selection.generationID)
            }
            guard let active = window.payload(for: sector), active.manifest.contains(location),
                  window.residentCount == 1, window.residentBytes == 4096 else { throw Failure.invalidRoute }
            heard = heard || simulation.observation == .hearing
            reached = reached || (heard && active.manifest.sectorID == 1 && simulation.pedestrianWalking)
            // Keep exact Float bits, including the pedestrian's position and hearing/sight state.
            let sense: Int64 = simulation.observation == .hearing ? 1 : simulation.observation == .sight ? 2 : 0
            let ai = (Int64(simulation.pedestrianPosition.x.bitPattern) << 2) | sense
            let physics = (UInt64(Float(point.y).bitPattern) << 32) | UInt64(Float(point.z).bitPattern)
            checkpoints.append(contentsOf: [
                .init(tick: tick, subsystem: "ai", value: ai),
                .init(tick: tick, subsystem: "movement", value: Int64(Float(point.x).bitPattern)),
                .init(tick: tick, subsystem: "objective", value: reached ? 1 : 0),
                .init(tick: tick, subsystem: "physics", value: Int64(bitPattern: physics)),
                .init(tick: tick, subsystem: "streaming", value: Int64(active.manifest.sectorID))
            ])
            guard let local = active.manifest.origin.relative(to: ContinuityRoute.base, maximumAxisOffsetMeters: 32)
            else { throw Failure.invalidRoute }
            scenes.append(.init(box: simulation.pose, pedestrian: simulation.pedestrianPosition,
                walking: simulation.pedestrianWalking, yaw: simulation.pedestrianYaw,
                sector: active.manifest.sectorID, origin: local, reached: reached))
        }
        try window.reconcile([]) { _ in throw Failure.invalidRoute }
        guard ledger.snapshot.liveLeaseCount == 0, window.residentCount == 0 else { throw Failure.invalidRoute }
    }
}
