import AegisCore

/// An observation order for the lab's fixed, validated checkpoint keys.
/// The combined public comparator still owns the first mismatch and exit code.
struct ReplayDifferences: Encodable {
    struct Change: Encodable {
        let subsystem: String
        let firstTick: UInt32
        let firstFrame: Int
        var lastTick: UInt32
        var changedTicks: Int
        var possibleContributors: [String] = []
    }

    let firstTick: UInt32
    let simultaneous: [String]
    let changes: [Change]
    let stateOnlyFrames: Int
    let imageOnlyFrames: Int
    let sharedFrames: Int

    init(session: ReplaySession, observations: [ReplayStateCheckpoint], gameplay: Bool, visual: Bool) throws {
        guard session.checkpoints.count == observations.count else { throw ReplayInputBundle.Failure.malformed }
        var byName = [String: Change]()
        var changedAt = [String: Set<UInt32>]()
        var states = Set<Int>()
        var images = Set<Int>()
        let frames = session.timeline.frames
        var index = 0
        for (lhs, rhs) in zip(session.checkpoints, observations) {
            guard lhs.tick == rhs.tick, lhs.subsystem == rhs.subsystem else { throw ReplayInputBundle.Failure.malformed }
            if lhs.value == rhs.value { continue }
            while index < frames.count && frames[index].lastTick < lhs.tick { index += 1 }
            guard index < frames.count else { throw ReplayInputBundle.Failure.malformed }
            let image = lhs.subsystem.hasPrefix("visual.")
            let name = image ? "image" : lhs.subsystem
            if image {
                // All four digest lanes describe one image.
                if !images.insert(index).inserted { continue }
            } else {
                states.insert(index)
                changedAt[name, default: []].insert(lhs.tick)
            }
            var change = byName[name] ?? Change(subsystem: name, firstTick: lhs.tick,
                firstFrame: index + 1, lastTick: lhs.tick, changedTicks: 0)
            change.lastTick = lhs.tick
            change.changedTicks += 1
            byName[name] = change
        }
        let ordered = byName.values.sorted { ($0.firstTick, $0.subsystem) < ($1.firstTick, $1.subsystem) }
        guard let first = ordered.first else { throw ReplayInputBundle.Failure.malformed }
        firstTick = first.firstTick
        simultaneous = ordered.filter { $0.firstTick == first.firstTick }.map(\.subsystem)
        stateOnlyFrames = visual ? states.subtracting(images).count : 0
        imageOnlyFrames = images.subtracting(states).count
        sharedFrames = states.intersection(images).count

        // Only report observed candidates along known lab data dependencies.
        // Co-occurrence is insufficient to attribute an image to a single cause.
        let inputs = ["streaming": ["movement"], "objective": ["ai", "streaming"],
                      "image": gameplay ? ["ai", "movement", "objective", "physics", "streaming"] : ["movement"]]
        changes = ordered.map { item in
            var change = item
            change.possibleContributors = (inputs[item.subsystem] ?? []).filter { name in
                guard let prior = byName[name] else { return false }
                // The objective latches. Direct inputs must still differ at the sample.
                if item.subsystem == "objective" { return prior.firstTick <= item.firstTick }
                return changedAt[name]?.contains(item.firstTick) == true
            }
            return change
        }
    }
}
