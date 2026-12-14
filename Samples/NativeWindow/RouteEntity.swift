import AegisCore
import AegisMetal

/// Single-owner columns are updated only between committed ticks.
@MainActor
final class RouteEntity {
    private let store: EntitySimulation
    private let identity: EntitySimulation.PersistentIdentities<UInt64>
    private let speed: EntitySimulation.Components<Double>
    private let appearance: EntitySimulation.Components<SceneRenderIdentifier>
    private let handle: SimulationEntity
    private var state: EntitySimulation.State
    private(set) var crossings = 0

    init(start: WorldPosition) throws {
        let simulation = try EntitySimulation(capacity: 1, maximumCellsPerTick: 1,
            maximumCandidatesPerTick: 1, maximumMutationsPerTick: 1, maximumQueuedDestructions: 1)
        store = simulation
        identity = .init(in: simulation)
        speed = .init(in: simulation)
        appearance = .init(in: simulation)
        state = .init(pose: SceneRenderPose(position: start, orientation: .identity,
                                           scale: .init(repeating: 0.86))!, cell: start.meters.x >= ContinuityRoute.base.meters.x + 2 ? 2 : 1, activation: .active)
        handle = try simulation.create(state)
        try identity.bind(103, to: handle)
        try speed.set(7.5, for: handle)
        try appearance.set(ContinuityRoute.boxID, for: handle)
    }

    var position: WorldPosition { state.pose.position }
    var renderID: SceneRenderIdentifier? { appearance[handle] }

    func advance(_ tick: Int, origin: WorldPosition, runtime: EngineRuntime) async throws -> SceneRenderPose {
        guard let rate = speed[handle] else { throw RenderError.resources }
        let motion = try runtime.submitJob(qos: .userInitiated, estimatedMemoryBytes: 4096) { [state] in
            let velocity = tick <= 16 ? rate : -rate
            guard let next = state.pose.position.offset(by: [velocity / 60, 0, 0]) else { throw RenderError.resources }
            return next
        }
        let point = try await motion.value()
        let x = point.meters.x - ContinuityRoute.base.meters.x
        guard let pose = SceneRenderPose(position: point, orientation: .identity, scale: state.pose.scale)
        else { throw RenderError.resources }
        let next = EntitySimulation.State(pose: pose, cell: x >= 2 ? 2 : 1, activation: .active)
        _ = try store.tick(seconds: 1.0 / 60, activeCells: [state.cell], origin: origin,
                           maximumAxisOffsetMeters: 16) { active in
            let matches = try store.query(speed, appearance, in: store.queryIndex(for: active))
            guard active.index == UInt64(tick - 1), matches.count == 1, let row = matches.first,
                  row.active.entity == handle, row.active.state == state,
                  row.first == 7.5, row.second == ContinuityRoute.boxID,
                  identity.entity(for: 103) == handle, identity.id(for: handle) == row.second.rawValue,
                  origin.offset(by: SIMD3<Double>(row.active.localPosition)) == state.pose.position
            else { throw RenderError.badCommand("Entity continuity at tick \(tick)") }
            return [.set(handle, next)]
        }
        if state.cell != next.cell { crossings += 1 }
        state = next
        guard store.completedTicks == tick, store.count == 1 else { throw RenderError.resources }
        return state.pose
    }
}
