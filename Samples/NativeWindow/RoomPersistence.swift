import AegisAssets
import AegisCore
import AegisMetal
import Foundation

private struct RoomSave: Codable, Equatable {
    let id: UInt64
    let sector: UInt64
    let tick: UInt64
    let position: SIMD3<Double>
}

extension RoomRoute {
    /// The room entity unloads. Its immutable mesh stays cached in the renderer.
    func sectorRestore() throws {
        let sim = try EntitySimulation(capacity: 2, maximumCellsPerTick: 1, maximumCandidatesPerTick: 2,
                                       maximumMutationsPerTick: 1, maximumQueuedDestructions: 1)
        let ids = EntitySimulation.PersistentIdentities<UInt64>(in: sim)
        let timestamps = EntitySimulation.Components<UInt64>(in: sim)
        let sector: UInt64 = 901
        let instance = try scene().instances[0]
        let original = try sim.create(.init(pose: instance.currentPose, cell: sector, activation: .active))
        try ids.bind(instance.entityIdentifier.rawValue, to: original)
        let tick = try sim.tick(seconds: 1.0 / 60, activeCells: [sector], origin: Self.base,
                                maximumAxisOffsetMeters: 32) { _ in [] }.tick
        guard let live = tick.activeEntities.first, let id = ids.id(for: live.entity) else { throw RenderError.resources }
        try timestamps.set(sim.completedTicks, for: original)
        let record = RoomSave(id: id, sector: live.state.cell, tick: sim.completedTicks,
                              position: live.state.pose.position.meters)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try CheckpointStore(directory: directory)
        try store.save(JSONEncoder().encode(record), validate: { _ = try JSONDecoder().decode(RoomSave.self, from: $0) })
        try sim.destroy(original)
        guard sim.count == 0, ids.entity(for: id) == nil, timestamps[original] == nil,
              let shifted = Self.base.offset(by: [4, 0, -4]) else { throw RenderError.resources }
        enum RestoreError: Error { case duplicate }
        func restore() throws -> SimulationEntity {
            guard let payload = try store.load() else { throw RenderError.resources }
            let saved = try JSONDecoder().decode(RoomSave.self, from: payload)
            guard saved == record, let point = WorldPosition(meters: saved.position),
                  let local = point.relative(to: shifted, maximumAxisOffsetMeters: 32),
                  let absolute = shifted.offset(by: SIMD3<Double>(local)), absolute == point,
                  let pose = SceneRenderPose(position: absolute, orientation: .identity) else { throw RenderError.resources }
            guard ids.entity(for: saved.id) == nil else { throw RestoreError.duplicate }
            let entity = try sim.create(.init(pose: pose, cell: saved.sector, activation: .active))
            try ids.bind(saved.id, to: entity)
            try timestamps.set(saved.tick, for: entity)
            return entity
        }
        let restored = try restore()
        do {
            _ = try restore()
            throw RenderError.badCommand("Duplicate room restored")
        } catch RestoreError.duplicate { }
        guard original != restored, sim.count == 1 else { throw RenderError.resources }
        _ = try sim.tick(seconds: 1.0 / 60, activeCells: [sector], origin: shifted,
                         maximumAxisOffsetMeters: 32) { update in
            guard update.activeEntities.count == 1, let entity = update.activeEntities.first,
                  entity.entity == restored, ids.id(for: entity.entity) == record.id,
                  entity.localPosition == [-4, 0, 4], entity.state.pose.position.meters == record.position,
                  timestamps[restored] == record.tick else { throw RenderError.resources }
            return []
        }
        print("Room entity restored once", record.id, record.sector, record.tick, record.position)
    }
}
