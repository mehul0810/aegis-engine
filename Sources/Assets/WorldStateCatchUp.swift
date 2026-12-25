/// Deterministic bounded catch-up across a caller-selected set of dormant
/// world pages. Reuses their existing pure event reducers and atomic
/// WorldStateGroup publication; no extra journal or save format.
public enum WorldStateCatchUp {
    public enum Failure: Error, Equatable { case invalidSelection, invalidBudget, attachedSimulation, inconsistentPage }

    public struct RegionProgress: Equatable, Sendable {
        public let region: UInt64
        public let completedOrPartialTick: UInt64
        public let appliedEvents: Int
        /// True only at the requested tick with no still-due events.
        public let readyForActivation: Bool
    }

    public struct Result: Sendable {
        public let group: WorldStateGroup
        public let target: UInt64
        public let regions: [RegionProgress]
        public let appliedEvents: Int
        public var allReadyForActivation: Bool { regions.allSatisfy(\.readyForActivation) }
    }

    /// Work on staged value copies. A throwing reducer leaves every input
    /// page unchanged, even when another region already made progress in
    /// the proposed batch. The reducer must be pure: no external effects or
    /// mutation of another region. Nonselected regions remain unchanged.
    ///
    /// Admit at most one group-wide event budget per invocation (zero is
    /// allowed to defer event work). Choose earliest due tick, then stable
    /// region ID, then that page's existing issued event ID order. Reduce
    /// contiguous events from the winning page together to avoid repeated
    /// queue compaction when other regions have no earlier due work.
    public static func advance(_ group: WorldStateGroup, regions selected: [UInt64],
                               to target: UInt64, maximumEvents: Int,
                               apply: (UInt64, WorldStatePage.Event, WorldStatePage.Delta) throws -> WorldStatePage.Delta
    ) throws -> Result {
        guard (0...WorldStatePage.maximumBatch).contains(maximumEvents) else { throw Failure.invalidBudget }
        guard group.simulation == nil else { throw Failure.attachedSimulation }
        guard (1...WorldStateGroup.maximumRegions).contains(selected.count),
              Set(selected).count == selected.count,
              selected.allSatisfy({ id in group.pages[id].map { $0.tick <= target } ?? false })
        else { throw Failure.invalidSelection }
        let ids = selected.sorted()
        var staged = group.pages
        var perRegion: [UInt64: Int] = [:]
        var total = 0

        while total < maximumEvents {
            var earliest: (region: UInt64, tick: UInt64)?
            var next: (region: UInt64, tick: UInt64)?
            for id in ids {
                guard let event = staged[id]?.pending.first, event.tick <= target else { continue }
                let item = (region: id, tick: event.tick)
                if earliest.map({ (item.tick, item.region) < ($0.tick, $0.region) }) ?? true {
                    next = earliest
                    earliest = item
                } else if next.map({ (item.tick, item.region) < ($0.tick, $0.region) }) ?? true {
                    next = item
                }
            }
            guard let winner = earliest else { break }
            guard var page = staged[winner.region] else { throw Failure.inconsistentPage }

            let chunk = page.pending.prefix(maximumEvents - total).prefix { event in
                event.tick <= target &&
                    (next.map { (event.tick, winner.region) < ($0.tick, $0.region) } ?? true)
            }
            guard let last = chunk.last else { throw Failure.inconsistentPage }
            let eventCount = chunk.count
            var invoked = 0
            try page.advanceEntities(to: last.tick, maximumEvents: eventCount) { event, previous in
                invoked += 1
                return try apply(winner.region, event, previous)
            }
            guard invoked == eventCount else { throw Failure.inconsistentPage }
            staged[winner.region] = page
            perRegion[winner.region, default: 0] += eventCount
            total += eventCount
        }

        var reports = [RegionProgress]()
        reports.reserveCapacity(ids.count)
        for id in ids {
            guard var page = staged[id] else { throw Failure.inconsistentPage }
            // Idle spans cost no event reductions. Do not advance a region's
            // clock past events that were deferred under the shared budget.
            let due = page.pending.first.map { $0.tick <= target } ?? false
            if !due && page.tick < target {
                guard try page.advanceEntities(to: target, maximumEvents: 1, apply: { _, _ in
                    throw Failure.inconsistentPage
                }) else { throw Failure.inconsistentPage }
                staged[id] = page
            }
            reports.append(.init(region: id, completedOrPartialTick: page.tick,
                                 appliedEvents: perRegion[id, default: 0],
                                 readyForActivation: !due && page.tick == target))
        }

        // The same page IDs and durable contents use the existing group
        // validation and expected-prior write path. No attached simulation
        // record is silently advanced or discarded.
        let updated = try WorldStateGroup(Array(staged.values))
        return .init(group: updated, target: target, regions: reports, appliedEvents: total)
    }
}
