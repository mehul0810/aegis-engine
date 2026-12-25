import Foundation

extension EntitySimulation {
    /// One detail lane's accepted service history. Construct with the same
    /// persistent identity map used by the consumer, and serialize with the
    /// store. This records optional refresh and critical detail receipts; it
    /// does not schedule authoritative gameplay, collision or navigation.
    public final class DetailReceipts {
        public enum Failure: Swift.Error, Equatable {
            case invalidTick, duplicatePlan, wrongPlan, missingReport, invalidIdentity
            case invalidCompletion, missingMandatory, alreadyReported
        }

        public struct Observation: Sendable {
            public let critical: Bool
            public let visible: Bool
            public let distance: Double
            public let predictedDistance: Double

            public init(critical: Bool, visible: Bool, distance: Double, predictedDistance: Double) {
                self.critical = critical
                self.visible = visible
                self.distance = distance
                self.predictedDistance = predictedDistance
            }
        }

        public struct Plan: Sendable {
            public let tickIndex: UInt64
            public let mandatory: [UInt64]
            public let optional: [UInt64]
            public let deferredCount: Int
            fileprivate let attempt: UInt64
            fileprivate let service: UUID
        }

        private struct Receipt {
            let id: UInt64
            let tick: UInt64
        }

        private struct Pending {
            let plan: Plan
            let entities: [UInt64: SimulationEntity]
            var completed: [UInt64]?
        }

        private weak var simulation: EntitySimulation?
        private let identities: EntitySimulation.PersistentIdentities<UInt64>
        private let history: EntitySimulation.Components<Receipt>
        private let service = UUID()
        private var pending: Pending?

        public init(in simulation: EntitySimulation, identities: EntitySimulation.PersistentIdentities<UInt64>) {
            self.simulation = simulation
            self.identities = identities
            history = .init(in: simulation)
        }

        /// Same generation and stable ID are required. Dormant entities may
        /// retain their receipt; destroyed slots or different IDs cannot inherit it.
        public func lastAcceptedDetailTick(for id: UInt64) -> UInt64? {
            guard let entity = identities.entity(for: id), let recorded = history[entity],
                  recorded.id == id else { return nil }
            return recorded.tick
        }

        /// Call once in the fixed-step callback. The existing relevance
        /// selector applies the shared grant, aging and deterministic order.
        /// The consumer allocates its total optional budget across any lanes.
        public func prepare(in tick: Tick, grant: OptionalWorkOrchestrator.Plan, now: UInt64,
                            maximumOptional: Int, nearDistance: Double, distantInterval: UInt64,
                            observe: (ActiveEntity) throws -> Observation) throws -> Plan {
            guard simulation?.detailTickIsOpen(tick) == true else { throw Failure.invalidTick }
            guard pending?.plan.attempt != tick.detailAttemptID else { throw Failure.duplicatePlan }
            var entityByID: [UInt64: SimulationEntity] = [:]
            entityByID.reserveCapacity(tick.activeEntities.count)
            let selection = try tick.selectDetail(plan: grant, now: now, maximumOptional: maximumOptional,
                nearDistance: nearDistance, distantInterval: distantInterval) { active in
                guard let id = identities.id(for: active.entity), id != 0,
                      entityByID.updateValue(active.entity, forKey: id) == nil else { throw Failure.invalidIdentity }
                let fact = try observe(active)
                let previous = history[active.entity]
                return .init(id: id, critical: fact.critical, visible: fact.visible,
                             distance: fact.distance, predictedDistance: fact.predictedDistance,
                             lastDetailTick: previous?.id == id ? previous?.tick : nil)
            }
            let plan = Plan(tickIndex: tick.index, mandatory: selection.mandatory, optional: selection.optional,
                            deferredCount: selection.deferredCount, attempt: tick.detailAttemptID, service: service)
            // Only admitted IDs need to be retained until the tick commits.
            let selected = plan.mandatory + plan.optional
            var selectedEntities: [UInt64: SimulationEntity] = [:]
            selectedEntities.reserveCapacity(selected.count)
            for id in selected {
                guard let entity = entityByID[id] else { throw Failure.invalidIdentity }
                selectedEntities[id] = entity
            }
            pending = .init(plan: plan, entities: selectedEntities, completed: nil)
            return plan
        }

        /// Report successful work before the callback returns. Failed or
        /// deferred optional work is omitted and remains due. Every critical
        /// detail ID must be reported; propagate refusal from the callback
        /// if required work could not complete.
        public func report(_ plan: Plan, in tick: Tick, completed: [UInt64]) throws {
            guard simulation?.detailTickIsOpen(tick) == true else { throw Failure.invalidTick }
            guard var current = pending, plan.service == service,
                  plan.attempt == tick.detailAttemptID, plan.attempt == current.plan.attempt else {
                throw Failure.wrongPlan
            }
            guard current.completed == nil else { throw Failure.alreadyReported }
            guard completed.count <= current.entities.count else { throw Failure.invalidCompletion }
            var unique = Set<UInt64>()
            for id in completed {
                guard current.entities[id] != nil, unique.insert(id).inserted else { throw Failure.invalidCompletion }
            }
            guard current.plan.mandatory.allSatisfy(unique.contains) else { throw Failure.missingMandatory }
            current.completed = completed.sorted()
            pending = current
        }

        /// Publish history only after the exact reported tick has succeeded.
        /// A mutation failure leaves receipt history untouched. A successful
        /// destroy/rebind removes stale recipients rather than transferring
        /// their receipts to the reused slot.
        @discardableResult
        public func commit(after result: TickResult) throws -> Int {
            guard let simulation, simulation.detailTickWasAccepted(result.tick) else { throw Failure.invalidTick }
            guard let current = pending, current.plan.attempt == result.tick.detailAttemptID else { throw Failure.wrongPlan }
            guard let completed = current.completed else { throw Failure.missingReport }
            var committed = 0
            for id in completed {
                guard let entity = current.entities[id], identities.entity(for: id) == entity else { continue }
                // Owner is idle and the identity still resolves this live
                // handle; serialized component writes cannot reject mid-batch.
                try history.set(.init(id: id, tick: result.tick.index), for: entity)
                committed += 1
            }
            pending = nil
            return committed
        }
    }
}
