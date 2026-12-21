/// Unit-cost planning over up to 64 game-defined positive facts. Supply only
/// facts known to this actor. Predicted effects never update NPCDecision memory.
public struct NPCActionPlanner: Sendable {
    public struct Action: Sendable {
        public let id: UInt64
        public let requires: UInt64
        public let adds: UInt64
        public let removes: UInt64

        public init(id: UInt64, requires: UInt64, adds: UInt64, removes: UInt64 = 0) {
            self.id = id
            self.requires = requires
            self.adds = adds
            self.removes = removes
        }
    }

    public enum Result: Sendable, Equatable {
        case plan([UInt64])
        case unreachable
        case budgetExhausted
    }

    private let actions: [Action]
    private let maximumStates: Int

    /// The initial state counts toward the limit. Reuse this domain across actors.
    public init?(actions: [Action], maximumStates: Int) {
        guard (1...32).contains(actions.count), (1...256).contains(maximumStates),
              actions.allSatisfy({ $0.adds != 0 && $0.adds & $0.removes == 0 }),
              Set(actions.map(\.id)).count == actions.count else { return nil }
        self.actions = actions.sorted { $0.id < $1.id }
        self.maximumStates = maximumStates
    }

    /// Shortest plan, breaking ties lexicographically by action ID. An empty
    /// plan means the goal already holds. Revalidate before committing each
    /// effect and replan from observed facts after interruption or failure.
    public func plan(known: UInt64, goal: UInt64) -> Result {
        if known & goal == goal { return .plan([]) }
        var queue: [(facts: UInt64, parent: Int, action: UInt64)] = [(known, -1, 0)]
        var seen: Set<UInt64> = [known]
        var cursor = 0
        while cursor < queue.count {
            let facts = queue[cursor].facts
            for action in actions where facts & action.requires == action.requires {
                let next = (facts & ~action.removes) | action.adds
                guard !seen.contains(next) else { continue }
                guard queue.count < maximumStates else { return .budgetExhausted }
                if next & goal == goal {
                    var steps = [action.id]
                    var index = cursor
                    while index > 0 {
                        steps.append(queue[index].action)
                        index = queue[index].parent
                    }
                    return .plan(steps.reversed())
                }
                seen.insert(next)
                queue.append((next, cursor, action.id))
            }
            cursor += 1
        }
        return .unreachable
    }
}
