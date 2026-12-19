/// Game-owned observations for one active entity. Critical work includes interaction,
/// mission and authority requirements. Never use visual distance to disable collision.
public struct SimulationRelevance: Sendable {
    public let id: UInt64
    public let critical: Bool
    public let visible: Bool
    public let distance: Double
    public let predictedDistance: Double
    public let lastDetailTick: UInt64?

    public init(id: UInt64, critical: Bool, visible: Bool, distance: Double,
                predictedDistance: Double, lastDetailTick: UInt64?) {
        self.id = id
        self.critical = critical
        self.visible = visible
        self.distance = distance
        self.predictedDistance = predictedDistance
        self.lastDetailTick = lastDetailTick
    }

    public enum Failure: Error { case invalidBudget, invalidObservation, duplicateIdentity }
    public struct Selection: Sendable {
        public let mandatory: [UInt64]
        public let optional: [UInt64]
        public let deferredCount: Int
    }
}

extension EntitySimulation.Tick {
    /// Call once within the owning tick. Every active entity still gets its authoritative
    /// update. Only extra detail is budgeted. Commit lastDetailTick after successful work.
    public func selectDetail(plan: OptionalWorkOrchestrator.Plan, now: UInt64,
                             maximumOptional: Int, nearDistance: Double, distantInterval: UInt64,
                             observe: (EntitySimulation.ActiveEntity) throws -> SimulationRelevance)
        throws -> SimulationRelevance.Selection {
        guard (0...EntitySimulation.maximumStoreCapacity).contains(maximumOptional),
              nearDistance.isFinite, nearDistance >= 0, distantInterval > 0 else {
            throw SimulationRelevance.Failure.invalidBudget
        }
        var seen = Set<UInt64>()
        var mandatory = [UInt64]()
        var due = [(id: UInt64, overdue: UInt64, visible: Bool, distance: Double)]()
        let limit = plan.allowsSimulationDetail(atMonotonicTimeNanoseconds: now) ? maximumOptional : 0
        for active in activeEntities {
            let item = try observe(active)
            guard item.distance.isFinite, item.distance >= 0,
                  item.predictedDistance.isFinite, item.predictedDistance >= 0,
                  item.lastDetailTick.map({ $0 < index }) ?? true else {
                throw SimulationRelevance.Failure.invalidObservation
            }
            guard seen.insert(item.id).inserted else { throw SimulationRelevance.Failure.duplicateIdentity }
            if item.critical {
                mandatory.append(item.id)
                continue
            }
            let distance = min(item.distance, item.predictedDistance)
            let interval = item.visible || distance <= nearDistance ? 1 : distantInterval
            // An unsampled entity is due immediately. Never add an interval to a tick near overflow.
            let age = item.lastDetailTick.map { index - $0 }
            if let age, age < interval { continue }
            due.append((item.id, age.map { $0 - interval } ?? index, item.visible, distance))
        }
        mandatory.sort()
        if limit > 0 {
            due.sort {
                if $0.overdue != $1.overdue { return $0.overdue > $1.overdue }
                if $0.visible != $1.visible { return $0.visible }
                if $0.distance != $1.distance { return $0.distance < $1.distance }
                return $0.id < $1.id
            }
        }
        let optional = due.prefix(limit).map(\.id)
        return .init(mandatory: mandatory, optional: optional, deferredCount: due.count - optional.count)
    }
}
